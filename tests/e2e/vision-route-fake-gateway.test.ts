import { afterEach, describe, expect, test } from "bun:test";
import { parseToolResultJson } from "./tool-result-json";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { spawnSync } from "node:child_process";
import {
  copyFileSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  truncateSync,
  writeFileSync,
} from "node:fs";
import { createServer, type AddressInfo, type Server, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, REPO_ROOT, runFx } from "../evals/eval-helpers";
import { jpegHeader, jpegPixelSize, paddedPng, solidGif, solidPng, storedScreenshotPng } from "./fixtures/image-encoding";
import { fakeGatewayFinalText, fakeGatewaySse, fakeGatewayTitleDefault, fakeGatewayToolCall, hasEmptyComposer, startDynamicFakeGateway, TITLE_GENERATION_MARKER, TmuxSession, tmuxAvailable, shellQuote, droppedPath } from "./tmux-helpers";
import { copyV1Fixture, rootSessionIds, savedSessionIds, savedText, sessionDir, storeRoot } from "./saved-sessions";
import { withoutCallDetails } from "./ask-tool-calls";

const TIMEOUT = 15_000;
/** What fx says when it cannot connect to the model catalog and withholds
 * earlier images (`catalogDownNotice` in `src/core/agent/runtime/orchestrator.zig`). */
const CATALOG_CONNECT_IMAGE_NOTICE =
  "fx couldn't connect to AI Gateway to load the model catalog, so earlier images aren't reaching the model until it loads. Check your network connection or firewall.";
const CATALOG_CONNECT_IMAGE_FAST_NOTICE =
  "fx couldn't connect to AI Gateway to load the model catalog, so earlier images aren't reaching the model and fast mode is off until it loads. Check your network connection or firewall.";
/** The line before the error for an image attached this turn
 * (`catalogUnreachableImageLine` in `src/core/agent/runtime/orchestrator.zig`). */
const CATALOG_CONNECT_ATTACHED_IMAGE_LINE =
  "fx couldn't connect to AI Gateway to load the model catalog, so it couldn't confirm that this model accepts images. Check your network connection or firewall.";
const GLM_MODEL = "zai/glm-5.2-fast";
const GEMINI_MODEL = "google/gemini-2.5-flash";
const KIMI_MODEL = "moonshotai/kimi-k3";
const IMAGE_PATH = join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png");

type CapturedRequest = {
  body: string;
  headers: Headers;
};

function sseText(text: string) {
  return new Response(
    [
      `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n`,
      `data: ${JSON.stringify({
        type: "finish",
        finishReason: { unified: "stop", raw: "stop" },
        usage: {
          inputTokens: { total: 11 },
          outputTokens: { total: 13 },
        },
      })}\n\n`,
      "data: [DONE]\n\n",
    ].join(""),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function sseToolCall(toolName: string, input: object, toolCallId: string) {
  return sseToolCalls([{ toolName, input, toolCallId }]);
}

function sseToolCalls(
  calls: Array<{ toolName: string; input: object; toolCallId: string }>,
) {
  return new Response(
    [
      ...calls.map(
        ({ toolName, input, toolCallId }) =>
          `data: ${JSON.stringify({ type: "tool-call", toolCallId, toolName, input })}\n\n`,
      ),
      `data: ${JSON.stringify({
        type: "finish",
        finishReason: { unified: "tool-calls", raw: "tool-calls" },
      })}\n\n`,
      "data: [DONE]\n\n",
    ].join(""),
    { headers: { "content-type": "text/event-stream" } },
  );
}

const VISION_RESULT = JSON.stringify({
  images: [
    {
      image_id: 1,
      status: "ok",
      summary: "FX logo in a square mark",
      visible_text: ["FX LOGO"],
      details: ["square layout"],
    },
  ],
});

function visionResult(imageId: number, summary: string) {
  return JSON.stringify({
    images: [
      {
        image_id: imageId,
        status: "ok",
        summary,
        visible_text: [`IMAGE ${imageId}`],
        details: ["deterministic fixture"],
      },
    ],
  });
}

function visionBatchResult(imageIds: number[]) {
  return JSON.stringify({
    images: imageIds.map((imageId) => ({
      image_id: imageId,
      status: "ok",
      summary: `summary-${imageId}`,
      visible_text: [],
      details: [],
    })),
  });
}

function filePartCount(body: string) {
  return body.match(/"type":"file"/g)?.length ?? 0;
}

function nativeFileParts(body: string) {
  return promptParts(body).filter(
    (part): part is Record<string, unknown> & { data: { type: string; data: string }; mediaType: string } =>
      part.type === "file" &&
      typeof part.mediaType === "string" &&
      typeof part.data === "object" &&
      part.data !== null &&
      (part.data as { type?: unknown }).type === "data" &&
      typeof (part.data as { data?: unknown }).data === "string",
  );
}

function expectVisionResponseFormat(body: string, imageCount: number) {
  const request = JSON.parse(body) as {
    responseFormat?: {
      type?: string;
      name?: string;
      schema?: {
        type?: string;
        required?: string[];
        additionalProperties?: boolean;
        properties?: {
          images?: {
            type?: string;
            minItems?: number;
            maxItems?: number;
            items?: {
              anyOf?: Array<{
                type?: string;
                required?: string[];
                additionalProperties?: boolean;
                properties?: Record<string, unknown>;
              }>;
            };
          };
        };
      };
    };
  };
  expect(request.responseFormat).toMatchObject({
    type: "json",
    name: "fx_vision_evidence",
    schema: {
      type: "object",
      required: ["images"],
      additionalProperties: false,
      properties: {
        images: {
          type: "array",
          minItems: imageCount,
          maxItems: imageCount,
        },
      },
    },
  });

  const alternatives = request.responseFormat?.schema?.properties?.images?.items?.anyOf;
  expect(alternatives).toHaveLength(2);
  expect(alternatives?.[0]).toMatchObject({
    type: "object",
    required: ["image_id", "status", "summary", "visible_text", "details"],
    additionalProperties: false,
    properties: {
      image_id: { type: "integer" },
      status: { type: "string", enum: ["ok"] },
      summary: { type: "string" },
      visible_text: { type: "array", items: { type: "string" } },
      details: { type: "array", items: { type: "string" } },
    },
  });
  expect(alternatives?.[1]).toMatchObject({
    type: "object",
    required: ["image_id", "status", "error"],
    additionalProperties: false,
    properties: {
      image_id: { type: "integer" },
      status: { type: "string", enum: ["failed"] },
      error: { type: "string", enum: ["vision_unavailable"] },
    },
  });
  expect(
    (alternatives?.[0].properties?.image_id as { enum?: unknown } | undefined)?.enum,
  ).toBeUndefined();
  expect(
    (alternatives?.[1].properties?.image_id as { enum?: unknown } | undefined)?.enum,
  ).toBeUndefined();
}

function startImageGateway(
  responses: Response[],
  onChatRequest?: (index: number, body: string) => void,
  catalogResponse?: Response,
) {
  const chatRequests: CapturedRequest[] = [];
  let catalogRequests = 0;
  const server = Bun.serve({
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/coding-agent/v1/models") {
        catalogRequests += 1;
        if (catalogResponse) return catalogResponse.clone();
        return Response.json({
          data: [
            {
              id: GEMINI_MODEL,
              type: "language",
              tags: ["vision", "file-input", "tool-use"],
            },
            {
              id: KIMI_MODEL,
              type: "language",
              tags: ["vision", "file-input", "tool-use"],
            },
            {
              id: GLM_MODEL,
              type: "language",
              tags: ["tool-use"],
            },
          ],
        });
      }
      if (req.method !== "POST") return new Response("not found", { status: 404 });
      const body = await req.text();
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
      chatRequests.push({ body, headers: req.headers });
      onChatRequest?.(chatRequests.length - 1, body);
      return responses.shift() ?? new Response("unexpected request", { status: 500 });
    },
  });

  return {
    baseUrl: `http://127.0.0.1:${server.port}`,
    chatUrl: `http://127.0.0.1:${server.port}/v4/ai/language-model`,
    chatRequests,
    get catalogRequests() {
      return catalogRequests;
    },
    stop() {
      server.stop(true);
    },
  };
}

/** A loopback URL whose port refuses connections: a server takes a free port
 * and closes it again. */
async function refusedLoopbackUrl(path: string): Promise<string> {
  const server = createServer();
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  await new Promise<void>(resolve => server.close(() => resolve()));
  return `http://127.0.0.1:${port}${path}`;
}

function createIsolatedRoot() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-vision-route-e2e-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission: {} }));
  return { root, home, workspace: realpathSync(workspace) };
}

function createScopedImageFixture(root: ReturnType<typeof createIsolatedRoot>) {
  const nested = join(root.workspace, "assets", "nested");
  const sibling = join(root.workspace, "sibling");
  mkdirSync(nested, { recursive: true });
  mkdirSync(sibling, { recursive: true });
  const imagePath = join(nested, "fixture.png");
  copyFileSync(IMAGE_PATH, imagePath);

  const rootRule = "IMAGE_CONTEXT_ROOT_SENTINEL";
  const nestedRule = "IMAGE_CONTEXT_NESTED_SENTINEL";
  const siblingRule = "IMAGE_CONTEXT_SIBLING_MUST_BE_ABSENT";
  writeFileSync(join(root.workspace, "AGENTS.md"), `${rootRule}\n`);
  writeFileSync(join(nested, "AGENTS.md"), `${nestedRule}\n`);
  writeFileSync(join(sibling, "AGENTS.md"), `${siblingRule}\n`);
  return { imagePath, rootRule, nestedRule, siblingRule };
}

// A copy inside the test's workspace: the fixture itself sits in fx's own
// checkout, whose AGENTS.md fx would add for an image from that repository.
function workspaceImage(root: ReturnType<typeof createIsolatedRoot>): string {
  const imagePath = join(root.workspace, "placeholder-logo.png");
  copyFileSync(IMAGE_PATH, imagePath);
  return imagePath;
}

function writeMarkedImage(imagePath: string, marker: string) {
  copyFileSync(IMAGE_PATH, imagePath);
  writeFileSync(
    imagePath,
    Buffer.concat([readFileSync(imagePath), Buffer.from(marker)]),
  );
  return readFileSync(imagePath).toString("base64");
}

// Damages image 1 of a copied v1 session past repair: its file no longer
// holds the image, and its digest is one no other image there shares, so
// an identical copy saved as a blob cannot restore it (D89).
function damageFirstV1Image(home: string, sessionId: string): void {
  const folder = join(home, ".fx", "sessions", sessionId);
  const snapshot = readdirSync(join(folder, "images")).find((name) => name.startsWith("image-1-"));
  expect(snapshot).toBeDefined();
  writeFileSync(join(folder, "images", snapshot!), "corrupt");
  const log = join(folder, "events.jsonl");
  const lines = readFileSync(log, "utf8").split("\n");
  const first = JSON.parse(lines[0]!);
  first.event.user.images[0].snapshot_sha256 = createHash("sha256").update("an image no other copy holds").digest("hex");
  lines[0] = JSON.stringify(first);
  writeFileSync(log, lines.join("\n"));
}

// A prompt image session `id` saved: its blob, which the saved prompt names
// by hash, without the image's bytes (D89).
function expectSavedBlob(home: string, id: string, base64: string): void {
  const bytes = Buffer.from(base64, "base64");
  const hash = createHash("sha256").update(bytes).digest("hex");
  expect(readFileSync(join(sessionDir(home, id), "blobs", hash))).toEqual(bytes);
  const saved = savedText(home, id);
  expect(saved).toContain(hash);
  expect(saved).not.toContain(base64);
}

function writeLegacyZeroImageSession(
  root: ReturnType<typeof createIsolatedRoot>,
  sessionId: string,
  imagePaths: [string, string, string, string],
) {
  const sessionDir = join(root.home, ".fx", "sessions", sessionId);
  mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(sessionDir, "session.json"),
    JSON.stringify({
      schema_version: 2,
      id: sessionId,
      created_at_ms: 1,
      updated_at_ms: 2,
      workspace_root: root.workspace,
      conversation_language: "en",
      history_len: 4,
      history: [
        {
          kind: "assistant",
          user: {
            text: "Legacy first image: [Image #1]",
            images: [{ path: imagePaths[0], media_type: "image/png" }],
          },
          assistant: "Legacy first answer.",
        },
        {
          kind: "assistant",
          user: {
            text: "Legacy second image: [Image #1]",
            images: [{ path: imagePaths[1], media_type: "image/png" }],
          },
          assistant: "Legacy second answer.",
        },
        {
          kind: "assistant",
          user: {
            text: "Legacy existing image: [Image #3]",
            images: [{ id: 3, path: imagePaths[2], media_type: "image/png" }],
          },
          assistant: "Legacy existing answer.",
        },
        {
          kind: "assistant",
          user: {
            text: "Legacy later image: [Image #9]",
            images: [{ path: imagePaths[3], media_type: "image/png" }],
          },
          assistant: "Legacy later answer.",
        },
      ],
      total_input_tokens: 0,
      total_output_tokens: 0,
    }) + "\n",
    { mode: 0o600 },
  );
}

function expectScopedImageContext(
  body: string,
  fixture: ReturnType<typeof createScopedImageFixture>,
) {
  expect(body).toContain(fixture.rootRule);
  expect(body).toContain(fixture.nestedRule);
  expect(body).not.toContain(fixture.siblingRule);
  expect(body.indexOf(fixture.rootRule)).toBeLessThan(body.indexOf(fixture.nestedRule));
}

function fakeGatewayEnv(
  root: ReturnType<typeof createIsolatedRoot>,
  gateway: ReturnType<typeof startImageGateway>,
  model: string,
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-vision-route-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: model,
  };
}

async function expectNonRegularVisionPathFailure(
  root: ReturnType<typeof createIsolatedRoot>,
  relativePath: string,
  recoveryText: string,
) {
  const gateway = startImageGateway([
    sseToolCall(
      "vision",
      { paths: [relativePath], focus: "inspect this path" },
      "vision_non_regular_path",
    ),
    sseText(recoveryText),
  ]);
  const stderrPath = join(root.root, "stderr.log");
  writeFileSync(stderrPath, "");
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: root.workspace,
      env: {
        ...fakeGatewayEnv(root, gateway, GLM_MODEL),
        FX_PERMISSION_MODE: "ask",
        FX_AUTO_UPGRADE: "0",
        NO_COLOR: "1",
      },
      stderrPath,
      width: 140,
      height: 50,
    });
    await session.waitForPane(hasEmptyComposer, TIMEOUT);
    await session.sendText("Inspect the requested path.");
    await session.waitForText(recoveryText, TIMEOUT);
    await session.waitForPane(hasEmptyComposer, TIMEOUT);

    expect(gateway.chatRequests).toHaveLength(2);
    expect(gateway.chatRequests[1]!.body).toContain(
      "Vision paths must reference regular files.",
    );
    expect(gateway.chatRequests[1]!.body).not.toContain('"type":"file"');
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    session = null;
  } finally {
    if (session) await session.kill();
    gateway.stop();
  }
}

async function expectChangedCanonicalVisionPathFailure(
  root: ReturnType<typeof createIsolatedRoot>,
  recoveryText: string,
  replaceTarget: (targetPath: string) => void,
  forbiddenPayload?: string,
  additionalHiddenPaths: string[] = [],
) {
  const targetPath = join(root.workspace, "target-a.png");
  const approvedPath = join(root.workspace, "approved.png");
  writeMarkedImage(targetPath, "TMUX_APPROVED_TARGET_A");
  symlinkSync(targetPath, approvedPath);
  writeFileSync(
    join(root.home, ".fx", "settings.json"),
    JSON.stringify({ permission_mode: "ask", permission: {} }),
  );
  const gateway = startImageGateway([
    sseToolCall(
      "vision",
      { paths: ["approved.png"], focus: "inspect the approved image path" },
      "vision_changed_canonical_path",
    ),
    sseText(recoveryText),
  ]);
  const stderrPath = join(root.root, "stderr.log");
  writeFileSync(stderrPath, "");
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: root.workspace,
      env: {
        ...fakeGatewayEnv(root, gateway, GLM_MODEL),
        FX_PERMISSION_MODE: "ask",
        FX_AUTO_UPGRADE: "0",
        NO_COLOR: "1",
      },
      stderrPath,
      width: 140,
      height: 50,
    });
    await session.waitForPane(hasEmptyComposer, TIMEOUT);
    await session.sendText("Inspect the approved image path.");
    await session.waitForText("Would you like to allow this action?", TIMEOUT);
    await session.waitForText(targetPath, TIMEOUT);

    replaceTarget(targetPath);
    await session.sendKeys("1");
    await session.sendKeys("Enter");
    await session.waitForText(recoveryText, TIMEOUT);
    await session.waitForPane(hasEmptyComposer, TIMEOUT);

    expect(gateway.chatRequests).toHaveLength(2);
    expect(gateway.chatRequests[1]!.body).not.toContain('"type":"file"');
    if (forbiddenPayload) {
      expect(gateway.chatRequests[1]!.body).not.toContain(forbiddenPayload);
    }
    expect(gateway.chatRequests[1]!.body).toContain(
      "Vision could not load an approved image path",
    );
    for (const request of gateway.chatRequests) {
      expect(request.body).not.toContain(targetPath);
      expect(request.body).not.toContain(approvedPath);
      for (const path of additionalHiddenPaths) {
        expect(request.body).not.toContain(path);
      }
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    session = null;
  } finally {
    if (session) await session.kill();
    gateway.stop();
  }
}

function parseFxJson(result: Awaited<ReturnType<typeof runFx>>) {
  expect(result.code, result.stdout + result.stderr).toBe(0);
  return JSON.parse(result.stdout.trim()) as {
    output: string;
    exit_code: number;
    model: string;
    session_id: string;
    tool_calls: Array<{ name: string; status: string }>;
  };
}

function parseFxErrorJson(result: Awaited<ReturnType<typeof runFx>>) {
  expect(result.code).toBe(1);
  return JSON.parse(result.stdout.trim()) as {
    output: string;
    exit_code: number;
    error: string;
  };
}

function textFromContent(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => {
      if (!part || typeof part !== "object") return "";
      const value = part as Record<string, unknown>;
      return value.type === "text" && typeof value.text === "string" ? value.text : "";
    })
    .join("\n");
}

function lastUserText(body: string): string {
  const parsed = JSON.parse(body) as { prompt: Array<{ role?: string; content?: unknown }> };
  const users = parsed.prompt.filter((entry) => entry.role === "user");
  expect(users.length).toBeGreaterThan(0);
  return textFromContent(users[users.length - 1].content);
}

/** The request's messages as the model sees them: role and content only. */
function promptMessages(body: string): Array<{ role: string; content: unknown }> {
  const parsed = JSON.parse(body) as { prompt: Array<{ role: string; content: unknown }> };
  return parsed.prompt.map(({ role, content }) => ({ role, content }));
}

function promptParts(body: string): Array<Record<string, unknown>> {
  const parsed = JSON.parse(body) as { prompt: Array<{ content?: unknown }> };
  return parsed.prompt.flatMap((message) =>
    Array.isArray(message.content)
      ? message.content.filter(
          (part): part is Record<string, unknown> => !!part && typeof part === "object",
        )
      : [],
  );
}

/** What Vision hands the model after a failed read (`outage_system_notice` in
 * `src/core/agent/runtime/vision_executor.zig`). */
const VISION_OUTAGE_NOTICE =
  "None of the requested images were read by Vision. You may retry Vision, change strategy, or answer without making visual claims.";

/** A provider's prompt cache covers a request only up to the first message
 * that differs from the request before it, so the next request must open with
 * every message the last one carried, byte for byte. */
function expectNextRequestExtends(previousBody: string, nextBody: string) {
  const previous = promptMessages(previousBody);
  const next = promptMessages(nextBody);
  expect(next.length).toBeGreaterThanOrEqual(previous.length);
  previous.forEach((message, index) => {
    expect(JSON.stringify(next[index])).toBe(JSON.stringify(message));
  });
}

function toolResultText(body: string, toolCallId: string): string {
  const result = promptParts(body).find(
    (part) => part.type === "tool-result" && part.toolCallId === toolCallId,
  );
  expect(result).toBeDefined();
  const output = result?.output as Record<string, unknown> | undefined;
  expect(typeof output?.value).toBe("string");
  return output?.value as string;
}

describe("Vision route fake Gateway", () => {
  test(
    "fx ask rejects missing images before Gateway startup in text and JSON modes",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([]);
      const missingPath = join(root.workspace, "missing-image.png");
      try {
        const textResult = await runFx(
          ["ask", "--no-save", "--image", missingPath, "Describe the image."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        expect(textResult.code).toBe(1);
        expect(textResult.stdout).toBe("");
        expect(textResult.stderr).toContain(missingPath);
        expect(textResult.stderr).toContain("image file not found");

        const jsonResult = await runFx(
          ["ask", "--json", "--no-save", "--image", missingPath, "Describe the image."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxErrorJson(jsonResult);
        expect(json.output).toBe("");
        expect(json.error).toContain("FileNotFound");
        expect(json.error).toContain(missingPath);
        expect(jsonResult.stderr).toBe("");
        expect(gateway.catalogRequests).toBe(0);
        expect(gateway.chatRequests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "an image over 20 MiB that fx cannot shrink is refused once before Gateway startup, the notice says why, and the TUI stays alive",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([]);
      const oversizedPath = join(root.workspace, "oversized.jpg");
      writeFileSync(oversizedPath, jpegHeader(640, 480));
      truncateSync(oversizedPath, 20 * 1024 * 1024 + 1);
      const notice = "is 20.0 MiB, more than the 20 MiB fx keeps of an image it cannot shrink (fx shrinks only PNG images), so fx did not attach it. Attach a smaller copy.";
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        const cliResult = await runFx(
          ["ask", "--no-save", "--image", oversizedPath, "Describe the image."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        expect(cliResult.code).toBe(1);
        expect(cliResult.stdout).toBe("");
        expect(cliResult.stderr).toContain(`oversized.jpg ${notice}`);
        expect(cliResult.stderr.split(notice)).toHaveLength(2);
        expect(gateway.catalogRequests).toBe(0);
        expect(gateway.chatRequests).toHaveLength(0);

        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 120,
          height: 40,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText(`/image ${oversizedPath}`);
        await session.waitForText("Attach a smaller copy.", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        const scrollback = await session.captureFullScrollback();
        const flat = scrollback.replace(/\s+/g, " ");
        expect(flat.split(`Image #1 (oversized.jpg) ${notice}`)).toHaveLength(2);
        expect(scrollback).not.toContain("attached image: oversized.jpg");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a pasted screenshot path over 20 MiB attaches as a JPEG copy a model takes, and the message sends",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([sseText("Large screenshot answer")]);
      const shotPath = join(root.workspace, "CleanShot 2026-12-10 at 11.47.56@2x.png");
      const screenshot = storedScreenshotPng(3024, 1964);
      expect(screenshot.length).toBeGreaterThan(20 * 1024 * 1024);
      writeFileSync(shotPath, screenshot);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 160,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        // A terminal pastes a copied screenshot's file path with its spaces and quotes escaped.
        await session.pasteText(droppedPath(shotPath));
        await session.waitForText("JPEG copy of", TIMEOUT);
        const draft = await session.captureFullScrollback();
        expect(draft).toContain("[Image 1]");
        expect(draft.replace(/\s+/g, " ")).toContain(
          "Image #1 (CleanShot 2026-12-10 at 11.47.56@2x.png) is a 3024×1964 PNG of 22.7 MiB, more than a model takes (5 MiB encoded and 8000 pixels per side), so fx attached a 2000×1299 JPEG copy of",
        );
        expect(draft).not.toContain("exceeds the 20 MiB limit");

        await session.sendText(" What is on this screen?");
        await session.waitForText("Large screenshot answer", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        expect(gateway.chatRequests).toHaveLength(1);
        const parts = nativeFileParts(gateway.chatRequests[0]!.body);
        expect(parts).toHaveLength(1);
        expect(parts[0]!.mediaType).toBe("image/jpeg");
        expect(parts[0]!.data.data.length).toBeLessThanOrEqual(5 * 1024 * 1024);
        expect(jpegPixelSize(Buffer.from(parts[0]!.data.data, "base64"))).toEqual({ width: 2000, height: 1299 });
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "fx ask gates GLM images through Vision without leaking paths",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "vision_1"),
        sseText(VISION_RESULT),
        sseText("GLM final image answer"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.exit_code).toBe(0);
        expect(json.output).toContain("GLM final image answer");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[2].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        expect(gateway.chatRequests[0].body).toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[0].body).toContain('"name":"vision"');
        expect(gateway.chatRequests[0].body).toContain("[Image #1]");
        expect(gateway.chatRequests[0].body).not.toContain('"type":"file"');
        expectScopedImageContext(gateway.chatRequests[0].body, fixture);
        expect(gateway.chatRequests[1].body).toContain('"type":"file"');
        expect(gateway.chatRequests[1].body).not.toContain(fixture.rootRule);
        expect(gateway.chatRequests[1].body).not.toContain(fixture.nestedRule);
        expect(gateway.chatRequests[2].body).toContain("FX LOGO");
        expect(gateway.chatRequests[2].body).not.toContain('"type":"file"');
        expectScopedImageContext(gateway.chatRequests[2].body, fixture);
        const finalUserText = lastUserText(gateway.chatRequests[2].body);
        expect(finalUserText).not.toContain(fixture.imagePath);
        expect(finalUserText).not.toContain(root.home);
        expect(finalUserText).not.toContain(root.workspace);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask recovers when the model rejects the post-Vision prompt as assistant prefill",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const prefillRejection = new Response(
        JSON.stringify({
          error: {
            message:
              "AI_APICallError: This model does not support assistant message prefill. " +
              "The conversation must end with a user message.",
          },
        }),
        { status: 400, headers: { "content-type": "application/json" } },
      );
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { image_ids: [1], focus: "describe the image" },
          "vision_prefill_recovery",
        ),
        sseText(VISION_RESULT),
        prefillRejection,
        sseText("Recovered final image answer"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.exit_code).toBe(0);
        expect(json.output).toContain("Recovered final image answer");
        expect(gateway.chatRequests).toHaveLength(4);

        const rejectedPrompt = JSON.parse(gateway.chatRequests[2].body).prompt;
        expect(rejectedPrompt.at(-1)).toMatchObject({ role: "tool" });
        const retryPrompt = JSON.parse(gateway.chatRequests[3].body).prompt;
        expect(retryPrompt.at(-1)).toMatchObject({ role: "user" });
        expect(JSON.stringify(retryPrompt.at(-1))).toContain(
          "Continue from the preceding tool result.",
        );
        expect(result.stderr).toBe("Inspecting images\n");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask executes path-source Vision and cleans transient snapshots without failure telemetry",
    async () => {
      const root = createIsolatedRoot();
      const imagePath = join(root.workspace, "path-source.png");
      const tracePath = join(root.root, "trace.log");
      const snapshotsBefore = readdirSync("/tmp")
        .filter((name) => name.startsWith("fx-image-snapshots-"))
        .sort();
      writeMarkedImage(imagePath, "HEADLESS_PATH_SOURCE");
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { paths: ["path-source.png"], focus: "inspect the supplied path" },
          "vision_path_source",
        ),
        sseText(visionResult(1, "path-source evidence")),
        sseText("Path-source final answer"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "Inspect the image at path=path-source.png.",
          ],
          {
            cwd: root.workspace,
            env: {
              ...fakeGatewayEnv(root, gateway, GLM_MODEL),
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "images",
            },
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("Path-source final answer");
        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[0]!.body).toContain('"name":"vision"');
        expect(gateway.chatRequests[0]!.body).toContain('"paths":{"type":"array"');
        expect(gateway.chatRequests[1]!.body).toContain('"type":"file"');
        expect(gateway.chatRequests[1]!.body).not.toContain(imagePath);
        expect(gateway.chatRequests[2]!.body).toContain("path-source evidence");
        expect(gateway.chatRequests[2]!.body).not.toContain(imagePath);
        expect(readFileSync(tracePath, "utf8")).not.toContain("snapshot_cleanup_failed");
        expect(
          readdirSync("/tmp")
            .filter((name) => name.startsWith("fx-image-snapshots-"))
            .sort(),
        ).toEqual(snapshotsBefore);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask returns a tool failure and goes on when two Vision paths name the same file",
    async () => {
      const root = createIsolatedRoot();
      copyFileSync(IMAGE_PATH, join(root.workspace, "logo.png"));
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { paths: ["logo.png", "./logo.png"], focus: "dup" },
          "vision_duplicate_path",
        ),
        sseText("Duplicate path final answer"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--json", "--no-save", "--no-color", "Inspect logo.png twice."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("Duplicate path final answer");
        expect(gateway.chatRequests).toHaveLength(2);
        expect(toolResultText(gateway.chatRequests[1]!.body, "vision_duplicate_path")).toContain(
          "Vision paths must reference different files; two paths resolve to the same file.",
        );
        expect(gateway.chatRequests[1]!.body).not.toContain('"type":"file"');
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "source replacement deletion and symlink retarget do not change captured Vision bytes",
    async () => {
      const cases: Array<{
        name: string;
        prepare: (root: ReturnType<typeof createIsolatedRoot>) => {
          imageArg: string;
          payloadA: string;
          payloadB?: string;
          mutate: () => void;
          paths: string[];
        };
      }> = [
        {
          name: "replace",
          prepare(root) {
            const imagePath = join(root.workspace, "replace.png");
            const payloadA = writeMarkedImage(imagePath, "SOURCE_REPLACE_A");
            const replacementPath = join(root.workspace, "replacement.png");
            const payloadB = writeMarkedImage(replacementPath, "SOURCE_REPLACE_B");
            return {
              imageArg: imagePath,
              payloadA,
              payloadB,
              paths: [imagePath, replacementPath],
              mutate: () => writeFileSync(imagePath, readFileSync(replacementPath)),
            };
          },
        },
        {
          name: "delete",
          prepare(root) {
            const imagePath = join(root.workspace, "delete.png");
            const payloadA = writeMarkedImage(imagePath, "SOURCE_DELETE_A");
            return {
              imageArg: imagePath,
              payloadA,
              paths: [imagePath],
              mutate: () => rmSync(imagePath, { force: true }),
            };
          },
        },
        {
          name: "symlink",
          prepare(root) {
            const targetA = join(root.workspace, "target-a.png");
            const targetB = join(root.workspace, "target-b.png");
            const linkPath = join(root.workspace, "linked.png");
            const payloadA = writeMarkedImage(targetA, "SOURCE_SYMLINK_A");
            const payloadB = writeMarkedImage(targetB, "SOURCE_SYMLINK_B");
            symlinkSync(targetA, linkPath);
            return {
              imageArg: linkPath,
              payloadA,
              payloadB,
              paths: [targetA, targetB, linkPath],
              mutate: () => {
                rmSync(linkPath, { force: true });
                symlinkSync(targetB, linkPath);
              },
            };
          },
        },
      ];

      for (const entry of cases) {
        const root = createIsolatedRoot();
        const fixture = entry.prepare(root);
        let mutated = false;
        const gateway = startImageGateway(
          [
            sseToolCall("vision", { image_ids: [1], focus: entry.name }, `vision_${entry.name}`),
            sseText(VISION_RESULT),
            sseText(`final ${entry.name}`),
          ],
          (index) => {
            if (index === 0 && !mutated) {
              mutated = true;
              fixture.mutate();
            }
          },
        );
        try {
          const result = await runFx(
            [
              "ask",
              "--json",
              "--auto",
              "--no-save",
              "--no-color",
              "--image",
              fixture.imageArg,
              `Inspect ${entry.name}.`,
            ],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, GLM_MODEL),
              timeoutMs: TIMEOUT,
            },
          );

          const json = parseFxJson(result);
          expect(json.output).toContain(`final ${entry.name}`);
          expect(gateway.chatRequests).toHaveLength(3);
          expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
          expect(gateway.chatRequests[1].body).toContain(fixture.payloadA);
          if (fixture.payloadB) expect(gateway.chatRequests[1].body).not.toContain(fixture.payloadB);
          for (const request of gateway.chatRequests) {
            for (const imagePath of fixture.paths) expect(request.body).not.toContain(imagePath);
            expect(request.body).not.toContain("data:image");
            expect(request.body).not.toContain("fx-image-snapshots");
            expect(request.body).not.toContain(".fx/sessions");
          }
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "required Vision rejects read_file and remains required before normal Vision recovery",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const forbiddenPath = join(root.workspace, "must-not-read.txt");
      const forbiddenContents = "FORBIDDEN_REQUIRED_VISION_READ_SENTINEL";
      writeFileSync(forbiddenPath, forbiddenContents);
      const gateway = startImageGateway([
        sseToolCall("read_file", { path: forbiddenPath }, "read_before_vision"),
        sseToolCall("read_file", [], "non_object_before_vision"),
        sseToolCall("vision", { image_ids: [1], focus: "inspect" }, "vision_after_rejection"),
        sseText(VISION_RESULT),
        sseText("Recovered after required Vision rejection"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("Recovered after required Vision rejection");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "read_file", status: "error" });
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "success" });
        expect(gateway.chatRequests).toHaveLength(5);
        expect(gateway.chatRequests[0].body).toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[1].body).toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[1].body).toContain("read_before_vision");
        expect(gateway.chatRequests[1].body).toContain(
          "Only Vision can be called while attached images are pending.",
        );
        expect(gateway.chatRequests[1].body).not.toContain(forbiddenContents);
        const rejectedCall = JSON.parse(gateway.chatRequests[2].body).prompt
          .flatMap((message: { content: unknown }) => Array.isArray(message.content) ? message.content : [])
          .find((part: { toolCallId?: string; type?: string }) => part.type === "tool-call" && part.toolCallId === "non_object_before_vision");
        expect(rejectedCall.input).toEqual({});
        expect(gateway.chatRequests[3].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(filePartCount(gateway.chatRequests[3].body)).toBe(1);
        expect(gateway.chatRequests[4].body).toContain("FX LOGO");
        expect(gateway.chatRequests[4].body).not.toContain(forbiddenContents);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask preserves native image parts for Gemini",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway([sseText("Gemini native image answer")]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.exit_code).toBe(0);
        expect(json.output).toContain("Gemini native image answer");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(1);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[0].body).toContain('"type":"file"');
        expect(gateway.chatRequests[0].body).not.toContain('"name":"vision"');
        expectScopedImageContext(gateway.chatRequests[0].body, fixture);
        expect(gateway.chatRequests[0].body).not.toContain(fixture.imagePath);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a resumed session's next request starts with the request that carried the image references",
    async () => {
      const root = createIsolatedRoot();
      const imagePath = join(root.workspace, "logo.png");
      copyFileSync(IMAGE_PATH, imagePath);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "vision_1"),
        sseText(VISION_RESULT),
        sseText("first answer"),
        sseText("second answer"),
      ]);
      try {
        const first = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--image", imagePath, "Describe the attached image."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.output).toContain("first answer");
        // The text-only route lists the image on the user's message; the
        // second request is Vision's own.
        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        const lastLive = gateway.chatRequests[2].body;
        expect(lastUserText(gateway.chatRequests[0].body)).toContain("<available_images>");

        const resumed = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", firstJson.session_id, "And once more."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(resumed).output).toContain("second answer");
        expect(gateway.chatRequests).toHaveLength(4);
        expectNextRequestExtends(lastLive, gateway.chatRequests[3].body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "each turn's next request starts with the last request of the turn before when later turns attach images too",
    async () => {
      const root = createIsolatedRoot();
      const firstImage = join(root.workspace, "logo.png");
      const secondImage = join(root.workspace, "second.png");
      copyFileSync(IMAGE_PATH, firstImage);
      writeFileSync(secondImage, solidPng(48, 32));
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "vision_1"),
        sseText(VISION_RESULT),
        sseText("first answer"),
        sseToolCall("vision", { image_ids: [2], focus: "describe the second image" }, "vision_2"),
        sseText(visionResult(2, "a gray rectangle")),
        sseText("second answer"),
        sseText("third answer"),
      ]);
      try {
        const env = fakeGatewayEnv(root, gateway, GLM_MODEL);
        const first = parseFxJson(await runFx(
          ["ask", "--json", "--auto", "--no-color", "--image", firstImage, "Describe the attached image."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        ));
        expect(first.output).toContain("first answer");
        expect(gateway.chatRequests).toHaveLength(3);

        const second = parseFxJson(await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", first.session_id, "--image", secondImage, "And this one?"],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        ));
        expect(second.output).toContain("second answer");
        expect(gateway.chatRequests).toHaveLength(6);
        expectNextRequestExtends(gateway.chatRequests[2].body, gateway.chatRequests[3].body);
        // Each image is listed once, on the message of the turn that attached it.
        const userTexts = (body: string) =>
          promptMessages(body)
            .filter((message) => message.role === "user")
            .map((message) => textFromContent(message.content));
        const secondTurn = userTexts(gateway.chatRequests[5].body);
        expect(secondTurn[0]).toContain("[Image #1]");
        expect(secondTurn[0]).not.toContain("[Image #2]");
        expect(secondTurn.at(-1)).toContain("[Image #2]");
        expect(secondTurn.at(-1)).not.toContain("[Image #1]");

        const third = parseFxJson(await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", first.session_id, "And the last word?"],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        ));
        expect(third.output).toContain("third answer");
        expect(gateway.chatRequests).toHaveLength(7);
        expectNextRequestExtends(gateway.chatRequests[5].body, gateway.chatRequests[6].body);
        // A turn with no image adds no list, and both earlier images stay named
        // on the messages they came with, so the model can still read them.
        const thirdTurn = userTexts(gateway.chatRequests[6].body);
        expect(thirdTurn.at(-1)).toContain("And the last word?");
        expect(thirdTurn.at(-1)).not.toContain("<available_images>");
        expect(thirdTurn.join("\n").split("[Image #1]")).toHaveLength(2);
        expect(thirdTurn.join("\n").split("[Image #2]")).toHaveLength(2);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 4,
  );

  test(
    "a resumed session's next request starts with the request that carried a native image",
    async () => {
      const root = createIsolatedRoot();
      const imagePath = join(root.workspace, "logo.png");
      copyFileSync(IMAGE_PATH, imagePath);
      const gateway = startImageGateway([sseText("first native answer"), sseText("second native answer")]);
      try {
        const first = parseFxJson(await runFx(
          ["ask", "--json", "--auto", "--no-color", "--image", imagePath, "Describe the attached image."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GEMINI_MODEL), timeoutMs: TIMEOUT },
        ));
        expect(first.output).toContain("first native answer");
        expect(gateway.chatRequests).toHaveLength(1);
        expect(gateway.chatRequests[0].body).not.toContain("<available_images>");

        const resumed = parseFxJson(await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", first.session_id, "And once more."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GEMINI_MODEL), timeoutMs: TIMEOUT },
        ));
        expect(resumed.output).toContain("second native answer");
        expect(gateway.chatRequests).toHaveLength(2);
        expectNextRequestExtends(gateway.chatRequests[0].body, gateway.chatRequests[1].body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "fx ask uses Kimi native vision without Vision tool",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway([sseText("Kimi native image answer")]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, KIMI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.exit_code).toBe(0);
        expect(json.output).toContain("Kimi native image answer");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(1);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(KIMI_MODEL);
        expect(gateway.chatRequests[0].body).toContain('"type":"file"');
        expect(gateway.chatRequests[0].body).not.toContain('"name":"vision"');
        expectScopedImageContext(gateway.chatRequests[0].body, fixture);
        expect(gateway.chatRequests[0].body).not.toContain(fixture.imagePath);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask names a PNG over 20 MiB that it cannot read to shrink, in text and JSON modes",
    async () => {
      const root = createIsolatedRoot();
      const brokenPath = join(root.workspace, "broken.png");
      // A PNG signature with no readable chunks after it.
      writeFileSync(brokenPath, Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));
      truncateSync(brokenPath, 25 * 1024 * 1024);
      const notice = "broken.png is 25.0 MiB, more than a model takes, and fx could not read this PNG to make a smaller copy, so fx did not attach it. Attach a smaller copy.";
      const gateway = startImageGateway([]);
      try {
        const textResult = await runFx(["ask", "--no-save", "--image", brokenPath, "Describe the image."], {
          cwd: root.workspace,
          env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
          timeoutMs: TIMEOUT,
        });
        expect(textResult.code).toBe(1);
        expect(textResult.stdout).toBe("");
        expect(textResult.stderr).toBe(`fx ask: failed to attach image "${brokenPath}": ${notice}\n`);

        const jsonResult = await runFx(["ask", "--json", "--no-save", "--image", brokenPath, "Describe the image."], {
          cwd: root.workspace,
          env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
          timeoutMs: TIMEOUT,
        });
        const json = parseFxErrorJson(jsonResult);
        expect(json.error).toBe(`ImageTooLarge: ${brokenPath}`);
        expect(jsonResult.stderr).toBe("");
        expect(gateway.chatRequests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask sends a JPEG copy of a byte-oversized PNG, and withholds a byte-oversized JPEG with a note",
    async () => {
      const root = createIsolatedRoot();
      const largestFittingRawImage = (5 * 1024 * 1024 * 3) / 4;
      const pngPath = join(root.workspace, "encoded-oversized.png");
      copyFileSync(IMAGE_PATH, pngPath);
      truncateSync(pngPath, largestFittingRawImage + 1);
      const jpegPath = join(root.workspace, "encoded-oversized.jpg");
      writeFileSync(jpegPath, jpegHeader(640, 480));
      truncateSync(jpegPath, largestFittingRawImage + 1);
      const gateway = startImageGateway([sseText("Byte-oversized PNG answer"), sseText("Byte-oversized JPEG answer")]);
      try {
        for (const [path, answer] of [[pngPath, "Byte-oversized PNG answer"], [jpegPath, "Byte-oversized JPEG answer"]] as const) {
          const result = await runFx(
            ["ask", "--json", "--no-save", "--no-color", "--image", path, "Describe the attached image."],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
              timeoutMs: TIMEOUT,
            },
          );
          const json = parseFxJson(result);
          expect(json.exit_code).toBe(0);
          expect(json.output).toContain(answer);
          expect(json.tool_calls).toHaveLength(0);
          expect(result.stderr).toBe("");
        }
        expect(gateway.chatRequests).toHaveLength(2);

        const pngParts = nativeFileParts(gateway.chatRequests[0]!.body);
        expect(pngParts).toHaveLength(1);
        expect(pngParts[0]!.mediaType).toBe("image/jpeg");
        expect(pngParts[0]!.data.data.length).toBeLessThanOrEqual(5 * 1024 * 1024);
        expect(gateway.chatRequests[0]!.body).not.toContain("then read_file the copy.");

        const jpegBody = gateway.chatRequests[1]!.body;
        expect(nativeFileParts(jpegBody)).toHaveLength(0);
        expect(jpegBody).toContain("This request permits at most 8000 per side and 5 MiB encoded per image.");
        expect(jpegBody).toContain("The original is saved at ");
        expect(jpegBody).toContain("then read_file the copy.");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask sends single-request native PNG images byte-for-byte below the 8000-pixel limit",
    async () => {
      const root = createIsolatedRoot();
      const widePath = join(root.workspace, "wide-screenshot.png");
      const original = solidPng(3420, 2224);
      writeFileSync(widePath, original);
      const gateway = startImageGateway([sseText("Wide native image answer")]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            widePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("Wide native image answer");
        expect(result.stderr).toBe("");
        expect(gateway.chatRequests).toHaveLength(1);
        const parts = nativeFileParts(gateway.chatRequests[0]!.body);
        expect(parts).toHaveLength(1);
        expect(parts[0]!.mediaType).toBe("image/png");
        expect(parts[0]!.data.data).toBe(original.toString("base64"));
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask names the saved copy of an attached image but not its source path",
    async () => {
      const root = createIsolatedRoot();
      const shotPath = join(root.workspace, "CleanShot 2026-10-18 at 4.36.41 PM@2x.png");
      const original = solidPng(40, 20);
      writeFileSync(shotPath, original);
      const gateway = startImageGateway([sseText("Located image answer")]);
      try {
        const result = await runFx(
          ["ask", "--json", "--image", shotPath, "Crop the attached screenshot."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GEMINI_MODEL), timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(result).output).toContain("Located image answer");
        expect(result.stderr).toBe("");
        expect(gateway.chatRequests).toHaveLength(1);
        const body = gateway.chatRequests[0]!.body;
        expect(nativeFileParts(body)).toHaveLength(1);
        const prompt = promptParts(body).find(
          (part) => part.type === "text" && String(part.text).endsWith("Crop the attached screenshot."),
        );
        const note = String(prompt?.text).match(
          /^\[Image #1 \(image\/png\) is saved at ("(?:[^"\\]|\\.)*")\.\]\n/,
        );
        expect(note).not.toBeNull();
        expect(body).not.toContain(shotPath);
        // The saved copy outlives the run and holds the bytes the model saw.
        const saved = JSON.parse(note![1]!) as string;
        expect(saved.startsWith(join(root.home, ".fx", "sessions"))).toBe(true);
        expect(readFileSync(saved)).toEqual(original);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask withholds native JPEG images over the 8000-pixel limit with saved-path guidance",
    async () => {
      const root = createIsolatedRoot();
      const photoPath = join(root.workspace, "photo.jpg");
      writeFileSync(photoPath, jpegHeader(8001, 1));
      const gateway = startImageGateway([sseText("Photo note answer")]);
      try {
        const result = await runFx(
          ["ask", "--json", "--no-save", "--image", photoPath, "Describe the attached image."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GEMINI_MODEL), timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(result).output).toContain("Photo note answer");
        expect(gateway.chatRequests).toHaveLength(1);
        const body = gateway.chatRequests[0]!.body;
        expect(nativeFileParts(body)).toHaveLength(0);
        expect(body).toContain(
          "[Image #1 not sent: image/jpeg is 8001x1 pixels. This request permits at most 8000 per side and 5 MiB encoded per image. The original is saved at ",
        );
        expect(body).toContain(
          "Use an available image tool to save a smaller copy to a new file ending in .jpg, then read_file the copy.",
        );
        expect(result.stderr).toBe("");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux consumes /image when its pasted path becomes a prompt attachment",
    async () => {
      const root = createIsolatedRoot();
      const photoPath = join(root.workspace, "photo.jpg");
      writeFileSync(photoPath, jpegHeader(8001, 1));
      const gateway = startImageGateway([
        sseText("TUI oversized image recovery answer"),
        sseText("TUI pasted slash image answer"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendLiteral("/image ");
        await session.pasteText(droppedPath(photoPath));
        await session.waitForText("[Image 1]", TIMEOUT);
        const draft = await session.captureFullScrollback();
        expect(draft).toContain("[Image 1]");
        expect(draft).not.toContain("/image ");
        await session.sendText(" Describe the attached image.");
        await session.waitForReplyAndTurnEnd("TUI oversized image recovery answer", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        const scrollback = await session.captureFullScrollbackEscapes();
        expect(scrollback).toContain("TUI oversized image recovery answer");
        expect(scrollback).not.toContain("An attached image was not sent");
        expect(scrollback).not.toContain("[Image #1 not sent");

        expect(gateway.chatRequests).toHaveLength(1);
        const body = gateway.chatRequests[0]!.body;
        expect(nativeFileParts(body)).toHaveLength(0);
        expect(body).toContain(
          "[Image #1 not sent: image/jpeg is 8001x1 pixels. This request permits at most 8000 per side and 5 MiB encoded per image. The original is saved at ",
        );
        expect(body).toContain("then read_file the copy.");

        await session.pasteText(`/image ${droppedPath(photoPath)}`);
        await session.waitForText("[Image 2]", TIMEOUT);
        const secondDraft = await session.captureFullScrollback();
        expect(secondDraft).toContain("[Image 2]");
        expect(secondDraft).not.toContain("/image ");
        await session.sendText(" Describe the second image.");
        await session.waitForReplyAndTurnEnd("TUI pasted slash image answer", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        expect(gateway.chatRequests).toHaveLength(2);
        expect(nativeFileParts(gateway.chatRequests[1]!.body)).toHaveLength(0);
        expect(gateway.chatRequests[1]!.body).toContain("then read_file the copy.");
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  for (const [refused, picked, label] of [
    [KIMI_MODEL, GLM_MODEL, "a vision model refuses an image and the person picks one without vision: the image goes through Vision"],
    [GLM_MODEL, KIMI_MODEL, "a model without vision refuses an image and the person picks a vision model: the image goes inline"],
  ] as const) {
    test.skipIf(!tmuxAvailable())(
      label,
      async () => {
        const root = createIsolatedRoot();
        const imagePath = workspaceImage(root);
        const responses: Response[] = [];
        // Answers by model, so the test holds however many requests the
        // refused model gets before the request waits for a pick.
        const gateway = startImageGateway(responses, (index, body) => {
          const model = gateway.chatRequests[index]!.headers.get("ai-language-model-id");
          if (model === refused) {
            responses.push(Response.json(
              { error: { message: `Model '${refused}' not found`, type: "model_not_found", code: "model_not_found" } },
              { status: 404 },
            ));
          } else if (model === GEMINI_MODEL) {
            responses.push(sseText(VISION_RESULT));
          } else if (!body.includes("FX LOGO") && body.includes('"name":"vision"')) {
            responses.push(sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "vision_after_pick"));
          } else {
            responses.push(sseText("PICKED_MODEL_IMAGE_ANSWER"));
          }
        });
        const stderrPath = join(root.root, "stderr.log");
        writeFileSync(stderrPath, "");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: root.workspace,
            env: {
              ...fakeGatewayEnv(root, gateway, refused),
              FX_AUTO_UPGRADE: "0",
              NO_COLOR: "1",
            },
            stderrPath,
            width: 140,
            height: 50,
          });
          await session.waitForPane(hasEmptyComposer, TIMEOUT);
          await session.sendLiteral("/image ");
          await session.pasteText(droppedPath(imagePath));
          await session.waitForText("[Image 1]", TIMEOUT);
          await session.sendText(" Describe the attached image.");
          await session.waitForAllText([`Model '${refused}' not found`, "press Esc"], TIMEOUT);
          await session.sendText(`/model ${picked}`);
          await session.waitForReplyAndTurnEnd("PICKED_MODEL_IMAGE_ANSWER", TIMEOUT);

          const sent = gateway.chatRequests.map(({ body, headers }) => ({ body, model: headers.get("ai-language-model-id") }));
          const firstPicked = sent.findIndex(({ model }) => model === picked);
          expect(firstPicked).toBeGreaterThan(0);
          expect(sent.slice(0, firstPicked).every(({ model }) => model === refused)).toBe(true);
          // The refused model's first request carried the image its own way.
          const firstRefused = sent[0]!.body;
          const pickedBody = sent[firstPicked]!.body;
          if (picked === GLM_MODEL) {
            expect(nativeFileParts(firstRefused)).toHaveLength(1);
            // The picked model reads no images, so the image waits for Vision.
            expect(sent.slice(firstPicked).map(({ model }) => model)).toEqual([GLM_MODEL, GEMINI_MODEL, GLM_MODEL]);
            expect(pickedBody).toContain('"toolChoice":{"type":"required"}');
            expect(pickedBody).toContain('"name":"vision"');
            expect(pickedBody).toContain("[Image #1]");
            expect(nativeFileParts(pickedBody)).toHaveLength(0);
            expect(nativeFileParts(sent[firstPicked + 1]!.body)).toHaveLength(1);
            expect(sent[firstPicked + 2]!.body).toContain("FX LOGO");
            expect(nativeFileParts(sent[firstPicked + 2]!.body)).toHaveLength(0);
          } else {
            expect(firstRefused).toContain('"name":"vision"');
            expect(nativeFileParts(firstRefused)).toHaveLength(0);
            // The picked model reads images, so the image goes inline and
            // Vision is not offered.
            expect(sent.slice(firstPicked).map(({ model }) => model)).toEqual([KIMI_MODEL]);
            expect(nativeFileParts(pickedBody)).toHaveLength(1);
            expect(pickedBody).not.toContain('"name":"vision"');
          }
          expect(readFileSync(stderrPath, "utf8")).toBe("");

          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          session = null;
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      60_000,
    );
  }

  // A launch shows the catalog the last one saved while its own fetch is out.
  // A model newer than that copy is unknown when its turn starts, once the
  // turn's wait for the fetch runs out, and listed by the time a request with
  // an image asks the catalog again. Every image choice for that request
  // follows the answer, and this model reads neither images nor tools
  // (`tests/tla/image_route/design/DESIGN.md` Q9).
  for (const shape of ["attached", "tool"] as const) {
    test.skipIf(!tmuxAvailable())(
      shape === "attached"
        ? "an image attached for a model newer than the saved catalog, without tools or image input, fails with the reason the catalog then gives"
        : "a tool image for a model newer than the saved catalog, without tools or image input, leaves the request as a note once the catalog answers",
      async () => {
        const root = createIsolatedRoot();
        const imagePath = workspaceImage(root);
        const MAIN = "test/vision-main";
        const PICKED = "test/new-toolless";
        const listedMain = { id: MAIN, type: "language", tags: ["tool-use", "vision", "file-input"] };
        // A catalog that lists parameters without `tools` says the model refuses them.
        const listedPicked = { id: PICKED, type: "language", tags: [], supported_parameters: ["max_tokens", "temperature"] };
        let listPicked = false;
        let holdModels = false;
        let releaseModels: () => void = () => {};
        const pickedBodies: string[] = [];
        const gateway: ReturnType<typeof startDynamicFakeGateway> = startDynamicFakeGateway(async (body) => {
          if (body.includes("FIRST_LAUNCH_HELLO")) return fakeGatewayFinalText("FIRST_LAUNCH_DONE");
          if (gateway.requests.at(-1)!.headers.get("ai-language-model-id") === PICKED) pickedBodies.push(body);
          // The turn's first request reads the image; a model that refuses
          // tools gets the call back as text, without its id.
          if (pickedBodies.length === 1) return fakeGatewayToolCall("read_logo", "read_file", { path: "placeholder-logo.png" });
          return fakeGatewayFinalText("TOOLLESS_ANSWER");
        }, {
          models: async () => {
            if (holdModels) await new Promise<void>((resolve) => (releaseModels = resolve));
            return listPicked ? [listedMain, listedPicked] : [listedMain];
          },
        });
        const env = {
          HOME: root.home,
          AI_GATEWAY_API_KEY: "fake-vision-route-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: MAIN,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "yolo",
          NO_COLOR: "1",
        };
        const catalogDir = join(root.home, ".fx", "model-catalog");
        let session: TmuxSession | null = null;
        try {
          // The first launch saves the catalog without the new model.
          session = await TmuxSession.create({ cmd: shellQuote(FX_BIN), cwd: root.workspace, env, width: 140, height: 50 });
          await session.waitForPane(hasEmptyComposer, TIMEOUT);
          await session.sendText("FIRST_LAUNCH_HELLO");
          await session.waitForReplyAndTurnEnd("FIRST_LAUNCH_DONE", TIMEOUT);
          await session.waitForPane(
            () => existsSync(catalogDir) && readdirSync(catalogDir).some((name) => name.endsWith(".json")),
            TIMEOUT,
          );
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          session = null;

          // The second launch's fetch lists the new model, and answers only
          // once the turn's request with an image is being built.
          listPicked = true;
          holdModels = true;
          const tracePath = join(root.root, "trace.log");
          const stderrPath = join(root.root, "stderr.log");
          writeFileSync(stderrPath, "");
          const preflights = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "")
            .split("\n")
            .filter((line) => line.includes("before_provider_preflight") && line.includes(`model=${PICKED}`)).length;
          session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: root.workspace,
            env: { ...env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,catalog" },
            stderrPath,
            width: 140,
            height: 50,
          });
          await session.waitForPane(hasEmptyComposer, TIMEOUT);
          // The saved copy does not list the model, so it goes as typed.
          await session.sendText(`/model ${PICKED}`);
          await session.waitForPane((pane) => hasEmptyComposer(pane) && pane.includes("new-toolless"), TIMEOUT);
          if (shape === "attached") {
            await session.sendLiteral("/image ");
            await session.pasteText(droppedPath(imagePath));
            await session.waitForText("[Image 1]", TIMEOUT);
            await session.sendText(" Describe the attached image.");
          } else {
            // A prompt that names the file would attach it; the tool reads it.
            await session.sendText("Look at the logo in this folder.");
          }
          // The turn's request with the image read the model's support while
          // the catalog could not name it; now the fetch may answer.
          await session.waitForPane(() => preflights() >= (shape === "attached" ? 1 : 2), TIMEOUT);
          releaseModels();
          if (shape === "attached") {
            await session.waitForText(`${PICKED} can't read images or use tools`, TIMEOUT);
            // No route reaches the model, so nothing was sent to it.
            expect(pickedBodies).toHaveLength(0);
          } else {
            await session.waitForReplyAndTurnEnd("TOOLLESS_ANSWER", TIMEOUT);
            expect(pickedBodies).toHaveLength(2);
            const body = pickedBodies[1]!;
            expect(nativeFileParts(body)).toHaveLength(0);
            expect(body).not.toContain('"name":"vision"');
            expect(body).toContain('"tools":[]');
            expect(body).toContain('"toolChoice":{"type":"none"}');
            expect(body).toContain("this model does not accept inline images and no vision fallback is available");
          }
          // The route once read the model's tools from before the catalog
          // answered, and the turn failed on a vision tool it could not send.
          const screen = await session.captureFullScrollback();
          expect(screen).not.toContain("vision tool not registered");
          expect(screen).not.toContain("VisionToolNotRegistered");
          expect(readFileSync(stderrPath, "utf8")).toBe("");

          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          session = null;
        } finally {
          releaseModels();
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      60_000,
    );
  }

  test.each(["plain", "prose-replay", "mixed-replay"] as const)(
    "saved unadvertised native Vision rejection recovers and is filtered after resume (%s)",
    async (shape) => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      if (shape === "mixed-replay") writeFileSync(join(root.workspace, "notes.txt"), "VISION_READ_SENTINEL\n");
      const gateway = startImageGateway([
        shape === "plain" ? sseToolCall("vision", { image_ids: [1], focus: "inspect" }, "native_vision") : fakeGatewaySse([
          { type: "reasoning-start", id: "reasoning" },
          { type: "reasoning-delta", id: "reasoning", delta: "Inspect the available evidence." },
          { type: "reasoning-end", id: "reasoning", providerMetadata: { vertex: { thoughtSignature: "retained-reasoning-signature" } } },
          ...(shape === "prose-replay" ? [{ type: "text-delta", id: "intro", delta: "I will inspect the image." }] : []),
          { type: "tool-call", toolCallId: "native_vision", toolName: "vision", input: { image_ids: [1], focus: "inspect" }, providerMetadata: { vertex: { thoughtSignature: "removed-vision-signature" } } },
          ...(shape === "mixed-replay" ? [{ type: "tool-call", toolCallId: "retained_read", toolName: "read_file", input: { path: "notes.txt" }, providerMetadata: { vertex: { thoughtSignature: "retained-read-signature" } } }] : []),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        sseText("Gemini recovered after rejected Vision"),
        sseText("Gemini continued without historical Vision evidence"),
      ]);
      try {
        const first = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const firstJson = parseFxJson(first);
        expect(firstJson.session_id.length).toBeGreaterThan(0);
        expect(firstJson.output).toContain("Gemini recovered after rejected Vision");
        expect(withoutCallDetails(firstJson.tool_calls)).toContainEqual({ name: "vision", status: "error" });
        expect(first.stderr).not.toContain("Inspecting images");
        expect(first.stderr).not.toContain("Vision is unavailable right now");
        expect(gateway.chatRequests).toHaveLength(2);
        expect(gateway.chatRequests[0].body).not.toContain('"name":"vision"');
        expect(gateway.chatRequests[0].body).not.toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[0].body).toContain('"type":"file"');

        const recoveryRequest = gateway.chatRequests[1];
        const recoveryParts = promptParts(recoveryRequest.body);
        expect(recoveryParts).toContainEqual(
          expect.objectContaining({
            type: "tool-call",
            toolCallId: "native_vision",
            toolName: "vision",
          }),
        );
        const rejectionResult = recoveryParts.find(
          (part) => part.type === "tool-result" && part.toolCallId === "native_vision",
        );
        expect(rejectionResult?.toolName).toBe("vision");
        const rejectionOutput = (rejectionResult?.output as { value?: unknown } | undefined)?.value;
        expect(typeof rejectionOutput).toBe("string");
        expect(parseToolResultJson(rejectionOutput as string)).toMatchObject({
          error: {
            type: "tool_execution_failed",
            tool_name: "vision",
            message: "Vision is unavailable for this request.",
          },
        });
        expect(rejectionOutput as string).not.toContain(fixture.imagePath);
        expect(filePartCount(recoveryRequest.body)).toBe(1);
        const eventsPath = join(sessionDir(root.home, firstJson.session_id), "log.jsonl");
        const originalEvents = readFileSync(eventsPath, "utf8");
        if (shape !== "plain") expect(savedText(root.home, firstJson.session_id)).toContain("removed-vision-signature");

        const resumed = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            firstJson.session_id,
            "Continue with the saved native image context.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const resumedJson = parseFxJson(resumed);
        expect(resumedJson.session_id).toBe(firstJson.session_id);
        expect(resumedJson.output).toContain(
          "Gemini continued without historical Vision evidence",
        );
        expect(resumedJson.tool_calls).toHaveLength(0);

        expect(gateway.chatRequests).toHaveLength(3);
        const resumedRequest = gateway.chatRequests[2];
        expect(filePartCount(resumedRequest.body)).toBe(1);
        expect(resumedRequest.body).not.toContain('"name":"vision"');
        expect(resumedRequest.body).not.toContain('"toolChoice":{"type":"required"}');
        expect(resumedRequest.body).not.toContain('"toolName":"vision"');
        expect(resumedRequest.body).not.toContain("native_vision");
        expect(resumedRequest.body).not.toContain("Vision is unavailable for this request.");
        expect(resumedRequest.body).not.toContain("removed-vision-signature");
        if (shape !== "plain") expect(resumedRequest.body).toContain("retained-reasoning-signature");
        if (shape === "prose-replay") expect(resumedRequest.body).toContain("I will inspect the image.");
        if (shape === "mixed-replay") {
          expect(resumedRequest.body).toContain("retained-read-signature");
          expect(resumedRequest.body).toContain("VISION_READ_SENTINEL");
          const parts = promptParts(resumedRequest.body);
          expect(parts.filter((part) => part.type === "tool-call")).toHaveLength(1);
          expect(parts.filter((part) => part.type === "tool-result")).toHaveLength(1);
        }
        expect(readFileSync(eventsPath, "utf8").startsWith(originalEvents)).toBe(true);
        for (const request of gateway.chatRequests) {
          expect(request.headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
          expect(request.body).not.toContain(fixture.imagePath);
        }
        const resumedUserText = lastUserText(resumedRequest.body);
        expect(resumedUserText).not.toContain(fixture.imagePath);
        expect(resumedUserText).not.toContain(root.home);
        expect(resumedUserText).not.toContain(root.workspace);

        const detail = await runFx(
          ["session", "--id", firstJson.session_id, "--json"],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        expect(detail.code).toBe(0);
        expect(detail.stderr).toBe("");
        const persisted = JSON.stringify(JSON.parse(detail.stdout));
        expect(persisted).toContain("native_vision");
        expect(persisted).toContain("Vision is unavailable for this request.");
        expect(gateway.chatRequests).toHaveLength(3);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "missing or corrupted owned snapshots fail without a Vision provider request",
    async () => {
      const cases = [
        {
          name: "deleted",
          damage(snapshotPath: string) {
            rmSync(snapshotPath, { force: true });
          },
        },
        {
          name: "corrupted",
          damage(snapshotPath: string) {
            writeFileSync(snapshotPath, Buffer.from("not the captured image"));
          },
        },
      ];

      for (const entry of cases) {
        const root = createIsolatedRoot();
        // A prompt image only an older fx's session file holds, damaged
        // before the session converts on its next open.
        const [sessionId] = copyV1Fixture(root.home, "image", 1, root.workspace) as [string];
        const imageDir = join(root.home, ".fx", "sessions", sessionId, "images");
        const snapshotNames = readdirSync(imageDir).filter((name) => name.endsWith(".bin"));
        expect(snapshotNames).toHaveLength(1);
        entry.damage(join(imageDir, snapshotNames[0]));
        const gateway = startImageGateway([
          sseToolCall("vision", { image_ids: [1], focus: entry.name }, `vision_${entry.name}`),
          sseText(`final ${entry.name}`),
        ]);
        try {
          const reread = await runFx(
            [
              "ask",
              "--json",
              "--auto",
              "--no-color",
              "--resume",
              sessionId,
              `Reread ${entry.name} image.`,
            ],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, GLM_MODEL),
              timeoutMs: TIMEOUT,
            },
          );
          const rereadJson = parseFxJson(reread);
          expect(rereadJson.output).toContain(`final ${entry.name}`);
          expect(withoutCallDetails(rereadJson.tool_calls)).toContainEqual({ name: "vision", status: "error" });
          expect(gateway.chatRequests).toHaveLength(2);
          expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
          expect(gateway.chatRequests[0].body).toContain('"name":"vision"');
          expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
          const resultText = toolResultText(
            gateway.chatRequests[1].body,
            `vision_${entry.name}`,
          );
          expect(resultText).toContain('"code":"image_unavailable"');
          expect(resultText).toContain('"retryable":false');
          expect(resultText).toContain(
            "do not retry the same snapshot unchanged",
          );
          expect(resultText).not.toContain("provider_response_invalid");
          expect(gateway.chatRequests[1].body).not.toContain("Vision is unavailable right now");
          expect(gateway.chatRequests[1].body).not.toContain(imageDir);
          expect(gateway.chatRequests[1].body).not.toContain("data:image");
          expect(
            gateway.chatRequests.some(
              (request) => request.headers.get("ai-language-model-id") === GEMINI_MODEL,
            ),
          ).toBe(false);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask applies image_adapter_output_bytes to Vision provider capture",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "vision_bound"),
        sseText(VISION_RESULT),
        sseText("bounded Vision answer"),
      ]);
      try {
        const result = await runFx(
          [
            "--context-limit",
            "image_adapter_output_bytes=64",
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("bounded Vision answer");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "error" });
        expect(result.stderr).toBe("Inspecting images\n");
        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        const resultText = toolResultText(gateway.chatRequests[2].body, "vision_bound");
        expect(resultText).toContain('"code":"output_limit_exceeded"');
        expect(resultText).toContain('"retryable":true');
        expect(resultText).toContain("narrower focus or fewer images");
        expect(resultText).not.toContain("provider_response_invalid");
        expect(
          gateway.chatRequests.filter(
            (request) => request.headers.get("ai-language-model-id") === GEMINI_MODEL,
          ),
        ).toHaveLength(1);
        expect(gateway.chatRequests[2].body).not.toContain(
          '"toolChoice":{"type":"required"}',
        );
        expect(gateway.chatRequests[2].body).not.toContain(
          "Tip: This model doesn’t support OCR",
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "text-only GLM ask resolves context capacity and exposes Vision without Vision IO",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([sseText("text only answer")]);
      try {
        const result = await runFx(
          ["ask", "--json", "--no-save", "--no-color", "Reply exactly OK."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.exit_code).toBe(0);
        expect(json.output).toContain("text only answer");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(1);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        expect(gateway.chatRequests[0].body).not.toContain('"type":"file"');
        expect(gateway.chatRequests[0].body).toContain('"name":"vision"');
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "text-only Kimi ask resolves capability and hides Vision",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([sseText("Kimi text only answer")]);
      try {
        const result = await runFx(
          ["ask", "--json", "--no-save", "--no-color", "Reply exactly OK."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, KIMI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.exit_code).toBe(0);
        expect(json.output).toContain("Kimi text only answer");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(1);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(KIMI_MODEL);
        expect(gateway.chatRequests[0].body).not.toContain('"type":"file"');
        expect(gateway.chatRequests[0].body).not.toContain('"name":"vision"');
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "catalog failure hides Vision and rejects unresolved image input",
    async () => {
      const textRoot = createIsolatedRoot();
      const textGateway = startImageGateway(
        [sseText("text answer without Vision")],
        undefined,
        new Response("catalog unavailable", { status: 503 }),
      );
      try {
        const textResult = await runFx(
          ["ask", "--json", "--no-save", "--no-color", "Reply exactly OK."],
          {
            cwd: textRoot.workspace,
            env: fakeGatewayEnv(textRoot, textGateway, KIMI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const textJson = parseFxJson(textResult);
        expect(textJson.exit_code).toBe(0);
        expect(textJson.output).toContain("text answer without Vision");
        expect(textGateway.catalogRequests).toBe(1);
        expect(textGateway.chatRequests).toHaveLength(1);
        expect(textGateway.chatRequests[0].body).not.toContain('"name":"vision"');
      } finally {
        textGateway.stop();
        rmSync(textRoot.root, { recursive: true, force: true });
      }

      const imageRoot = createIsolatedRoot();
      const fixture = createScopedImageFixture(imageRoot);
      const imageGateway = startImageGateway(
        [],
        undefined,
        new Response("catalog unavailable", { status: 503 }),
      );
      try {
        const imageResult = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: imageRoot.workspace,
            env: fakeGatewayEnv(imageRoot, imageGateway, KIMI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const imageJson = parseFxErrorJson(imageResult);
        expect(imageJson.error).toContain("ModelImageCapabilityUnavailable");
        expect(imageGateway.catalogRequests).toBe(1);
        expect(imageGateway.chatRequests).toHaveLength(0);
      } finally {
        imageGateway.stop();
        rmSync(imageRoot.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "catalog failure explains unresolved image capability in text mode",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway(
        [],
        undefined,
        new Response("catalog unavailable", { status: 503 }),
      );
      try {
        const result = await runFx(
          [
            "ask",
            "--no-save",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, KIMI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(1);
        expect(result.stdout).toBe("");
        expect(result.stderr).toBe(
          "fx ask: Unable to verify image support for this model, so the image was not sent. Try again later, choose another model, or remove the image.\n",
        );
        expect(result.stderr).not.toContain("ModelImageCapabilityUnavailable");
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "an attached image names the failed connection first when the catalog cannot connect",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway([]);
      const env = {
        ...fakeGatewayEnv(root, gateway, KIMI_MODEL),
        FX_TEST_GATEWAY_MODELS_URL: await refusedLoopbackUrl("/coding-agent/v1/models"),
      };
      try {
        const text = await runFx(
          ["ask", "--no-save", "--no-color", "--image", fixture.imagePath, "Describe the attached image."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(text.code).toBe(1);
        expect(text.stdout).toBe("");
        expect(text.stderr).toBe(
          `${CATALOG_CONNECT_ATTACHED_IMAGE_LINE}\nfx ask: Unable to verify image support for this model, so the image was not sent. Try again later, choose another model, or remove the image.\n`,
        );

        // JSON output keeps its error code; the cause line stays on stderr.
        const json = await runFx(
          ["ask", "--json", "--no-save", "--no-color", "--image", fixture.imagePath, "Describe the attached image."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(parseFxErrorJson(json).error).toBe("ModelImageCapabilityUnavailable");
        expect(json.stderr).toBe(`${CATALOG_CONNECT_ATTACHED_IMAGE_LINE}\n`);
        expect(gateway.chatRequests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "an image from a folder with its own rules leaves the earlier request unchanged and brings the rules at the end",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const gateway = startImageGateway([sseText("First answer."), sseText("It shows a logo.")]);
      try {
        const env = fakeGatewayEnv(root, gateway, KIMI_MODEL);
        const first = parseFxJson(
          await runFx(["ask", "--json", "--auto", "--no-color", "Hello there."], {
            cwd: root.workspace,
            env,
            timeoutMs: TIMEOUT,
          }),
        );
        // The next turn runs in a new process and attaches an image from a
        // folder whose rules the session has not seen.
        const second = parseFxJson(
          await runFx(
            [
              "ask",
              "--json",
              "--auto",
              "--no-color",
              "--resume",
              first.session_id,
              "--image",
              fixture.imagePath,
              "Describe the attached image.",
            ],
            { cwd: root.workspace, env, timeoutMs: TIMEOUT },
          ),
        );
        expect(second.output).toContain("It shows a logo.");
        expect(gateway.chatRequests).toHaveLength(2);

        const before = promptMessages(gateway.chatRequests[0].body);
        const after = promptMessages(gateway.chatRequests[1].body);
        // The instructions and everything else the first request sent come
        // back byte for byte, so the provider's cached prefix still matches.
        expect(after.slice(0, before.length)).toEqual(before);
        for (const message of after.filter((entry) => entry.role === "system")) {
          expect(JSON.stringify(message.content)).not.toContain(fixture.nestedRule);
        }
        expect(JSON.stringify(before)).toContain(fixture.rootRule);

        // The folder's rules still arrive, once, on the turn's own message,
        // after the text the user sent.
        const secondBody = gateway.chatRequests[1].body;
        expect(secondBody.split(fixture.nestedRule)).toHaveLength(2);
        expect(secondBody).not.toContain(fixture.siblingRule);
        const finalUser = after[after.length - 1]!;
        expect(finalUser.role).toBe("user");
        const finalText = textFromContent(finalUser.content);
        expect(finalText).toContain(fixture.nestedRule);
        expect(finalText.indexOf("Describe the attached image.")).toBeLessThan(finalText.indexOf(fixture.nestedRule));
        expect(finalText).toContain('from="assets/nested/AGENTS.md" scope="assets/nested"');
        expect(finalText).not.toContain(root.workspace);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a resumed text-only turn is sent while the catalog is down, with the earlier image withheld",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const imageData = readFileSync(fixture.imagePath).toString("base64");
      const up = startImageGateway([sseText("It shows a logo.")]);
      const down = startImageGateway(
        [sseText("Text turn answered")],
        undefined,
        new Response("catalog unavailable", { status: 503 }),
      );
      try {
        const first = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--image", fixture.imagePath, "Describe the attached image."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, up, KIMI_MODEL), timeoutMs: TIMEOUT },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.exit_code).toBe(0);
        expect(up.chatRequests[0]!.body).toContain(imageData);

        // The next turn, in a new process, cannot reach the catalog.
        const resumed = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", firstJson.session_id, "Testing"],
          { cwd: root.workspace, env: fakeGatewayEnv(root, down, KIMI_MODEL), timeoutMs: TIMEOUT },
        );
        const resumedJson = parseFxJson(resumed);
        expect(resumedJson.exit_code).toBe(0);
        expect(resumedJson.output).toContain("Text turn answered");
        expect(down.chatRequests).toHaveLength(1);
        const body = down.chatRequests[0]!.body;
        expect(filePartCount(body)).toBe(0);
        expect(body).not.toContain(imageData);
        expect(body).not.toContain('"name":"vision"');
        expect(body).toContain("[Image #1 was not sent with this request: fx could not confirm image input support");
        expect(resumed.stderr.split("Earlier images aren't reaching the model right now")).toHaveLength(2);
        expect(resumed.stderr).not.toContain("Unable to verify image support");
      } finally {
        up.stop();
        down.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a resumed turn names the connection failure once when the catalog cannot connect, with and without fast mode",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const imageData = readFileSync(fixture.imagePath).toString("base64");
      const up = startImageGateway([sseText("It shows a logo.")]);
      const down = startImageGateway([sseText("Standard turn answered"), sseText("Fast turn answered")]);
      try {
        const first = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--image", fixture.imagePath, "Describe the attached image."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, up, KIMI_MODEL), timeoutMs: TIMEOUT },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.exit_code).toBe(0);

        // Each later turn runs in a new process whose catalog port refuses
        // connections, the first one with fast mode off.
        const env = {
          ...fakeGatewayEnv(root, down, KIMI_MODEL),
          FX_TEST_GATEWAY_MODELS_URL: await refusedLoopbackUrl("/coding-agent/v1/models"),
        };
        const standard = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", firstJson.session_id, "Testing"],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(standard).output).toContain("Standard turn answered");
        expect(standard.stderr.split(CATALOG_CONNECT_IMAGE_NOTICE)).toHaveLength(2);
        expect(standard.stderr).not.toContain("fast mode");
        expect(standard.stderr).not.toContain("Earlier images aren't reaching the model right now");

        // The resumed session keeps its own preferences, so --fast turns fast
        // mode on for this run.
        const fast = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--fast", "--resume", firstJson.session_id, "Testing again"],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(fast).output).toContain("Fast turn answered");
        // One line names the connection, the image, and fast mode together.
        expect(fast.stderr.split(CATALOG_CONNECT_IMAGE_FAST_NOTICE)).toHaveLength(2);
        expect(fast.stderr.split("couldn't connect")).toHaveLength(2);
        expect(fast.stderr).not.toContain("Fast mode is unavailable");
        expect(fast.stderr).not.toContain("Earlier images aren't reaching the model right now");

        expect(down.chatRequests).toHaveLength(2);
        for (const request of down.chatRequests) {
          expect(request.body).not.toContain(imageData);
          expect(request.body).toContain("[Image #1 was not sent with this request: fx could not confirm image input support");
        }
      } finally {
        up.stop();
        down.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "Vision outage is an ordinary failed tool result with the exact notice",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "vision_outage"),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        sseText("Vision unavailable final answer"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--no-save",
            "--no-color",
            "--image",
            workspaceImage(root),
            "Describe the attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("Vision unavailable final answer");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "error" });
        expect(result.stderr).toContain("Inspecting images\n");
        expect(result.stderr).toContain(
          "Tip: This model doesn’t support OCR, and Vision is unavailable right now. Try switching to a vision-capable model.",
        );
        expect(gateway.catalogRequests).toBe(1);
        expect(gateway.chatRequests.length).toBeGreaterThanOrEqual(3);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        const providerRequests = gateway.chatRequests.slice(1, -1);
        for (const request of providerRequests) {
          expect(request.headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
          expect(request.body).toContain('"type":"file"');
        }
        expect(gateway.chatRequests.at(-1)?.headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        const resultText = toolResultText(
          gateway.chatRequests.at(-1)!.body,
          "vision_outage",
        );
        expect(resultText).toContain('"code":"vision_unavailable"');
        expect(resultText).toContain('"retryable":true');
        expect(resultText).toContain("Retry later, change model or strategy");
        expect(gateway.chatRequests.at(-1)?.body).toContain(
          "None of the requested images were read by Vision.",
        );
        expect(gateway.chatRequests.at(-1)?.body).not.toContain(
          '"toolChoice":{"type":"required"}',
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a resumed session's next request starts with the request that carried the Vision outage notice",
    async () => {
      const root = createIsolatedRoot();
      copyFileSync(IMAGE_PATH, join(root.workspace, "logo.png"));
      const gateway = startImageGateway([
        sseToolCall("vision", { paths: ["logo.png"], focus: "describe the image" }, "vision_outage"),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        sseText("Vision unavailable final answer"),
        sseText("second turn answered"),
      ]);
      try {
        const first = await runFx(
          ["ask", "--json", "--auto", "--no-color", "Describe logo.png."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.output).toContain("Vision unavailable final answer");
        const turnEnd = gateway.chatRequests.length - 1;
        expect(gateway.chatRequests[turnEnd].body).toContain(VISION_OUTAGE_NOTICE);

        const resumed = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", firstJson.session_id, "And once more."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(resumed).output).toContain("second turn answered");
        expect(gateway.chatRequests).toHaveLength(turnEnd + 2);
        expectNextRequestExtends(gateway.chatRequests[turnEnd].body, gateway.chatRequests[turnEnd + 1].body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a request that fails once after the Vision outage notice is sent again with it, and the next request extends the one that went through",
    async () => {
      const root = createIsolatedRoot();
      copyFileSync(IMAGE_PATH, join(root.workspace, "logo.png"));
      const gateway = startImageGateway([
        sseToolCall("vision", { paths: ["logo.png"], focus: "describe the image" }, "vision_outage"),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        // The request that carries the notice fails once, then goes through.
        new Response("bad gateway", { status: 502 }),
        sseText("Vision unavailable final answer"),
        sseText("second turn answered"),
      ]);
      try {
        const first = await runFx(
          ["ask", "--json", "--auto", "--no-color", "Describe logo.png."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: 60_000 },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.output).toContain("Vision unavailable final answer");
        const sent = gateway.chatRequests.length - 2;
        expect(gateway.chatRequests[sent].body).toContain(VISION_OUTAGE_NOTICE);
        expectNextRequestExtends(gateway.chatRequests[sent].body, gateway.chatRequests[sent + 1].body);

        const resumed = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", firstJson.session_id, "And once more."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(resumed).output).toContain("second turn answered");
        expect(gateway.chatRequests).toHaveLength(sent + 3);
        expectNextRequestExtends(gateway.chatRequests[sent + 1].body, gateway.chatRequests[sent + 2].body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  test(
    "a scoped rules note delivered in the Vision outage notice's step comes before it, and the resumed request extends the last one",
    async () => {
      const root = createIsolatedRoot();
      mkdirSync(join(root.workspace, "sub"), { recursive: true });
      copyFileSync(IMAGE_PATH, join(root.workspace, "sub", "logo.png"));
      writeFileSync(join(root.workspace, "sub", "a.txt"), "plain text file\n");
      writeFileSync(join(root.workspace, "sub", "AGENTS.md"), "SUBRULES_MARKER: describe images briefly.\n");
      const gateway = startImageGateway([
        // One step: a read that reaches the folder with its own rules, and the
        // Vision call whose outage hands the model a notice.
        sseToolCalls([
          { toolName: "read_file", input: { path: "sub/a.txt" }, toolCallId: "read_a" },
          { toolName: "vision", input: { paths: ["sub/logo.png"], focus: "describe the image" }, toolCallId: "vision_outage" },
        ]),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        sseText("Vision unavailable final answer"),
        sseText("second turn answered"),
      ]);
      try {
        const first = await runFx(
          ["ask", "--json", "--auto", "--no-color", "Describe sub/logo.png."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.output).toContain("Vision unavailable final answer");
        const turnEnd = gateway.chatRequests.length - 1;
        const lastBody = gateway.chatRequests[turnEnd].body;
        expect(lastBody).toContain(VISION_OUTAGE_NOTICE);
        expect(lastBody).toContain("SUBRULES_MARKER");
        // The step's notes come before its steering at the boundary.
        expect(lastBody.indexOf("SUBRULES_MARKER")).toBeLessThan(lastBody.indexOf(VISION_OUTAGE_NOTICE));

        const resumed = await runFx(
          ["ask", "--json", "--auto", "--no-color", "--resume", firstJson.session_id, "And once more."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT },
        );
        expect(parseFxJson(resumed).output).toContain("second turn answered");
        expect(gateway.chatRequests).toHaveLength(turnEnd + 2);
        expectNextRequestExtends(gateway.chatRequests[turnEnd].body, gateway.chatRequests[turnEnd + 1].body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "cold resume rebases image ids and preserves authority across both model-switch directions",
    async () => {
      const root = createIsolatedRoot();
      const fixture = createScopedImageFixture(root);
      const secondImagePath = join(root.workspace, "second.png");
      copyFileSync(IMAGE_PATH, secondImagePath);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "first image" }, "vision_first"),
        sseText(visionResult(1, "first image evidence")),
        sseText("text route completed"),
        sseText("native route completed"),
        sseToolCall("vision", { image_ids: [2], focus: "reread second image" }, "vision_second"),
        sseText(visionResult(2, "second image evidence")),
        sseText("historical reread completed"),
      ]);
      try {
        const first = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--image",
            fixture.imagePath,
            "Inspect the first image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const firstJson = parseFxJson(first);
        expect(firstJson.session_id.length).toBeGreaterThan(0);
        expect(withoutCallDetails(firstJson.tool_calls)).toContainEqual({ name: "vision", status: "success" });

        const native = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            firstJson.session_id,
            "--image",
            secondImagePath,
            "Inspect the new image natively.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const nativeJson = parseFxJson(native);
        expect(nativeJson.session_id).toBe(firstJson.session_id);
        expect(nativeJson.output).toContain("native route completed");
        expect(nativeJson.tool_calls).toHaveLength(0);

        const reread = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            firstJson.session_id,
            "Reread only the second historical image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const rereadJson = parseFxJson(reread);
        expect(rereadJson.session_id).toBe(firstJson.session_id);
        expect(rereadJson.output).toContain("historical reread completed");
        expect(withoutCallDetails(rereadJson.tool_calls)).toContainEqual({ name: "vision", status: "success" });

        expect(gateway.chatRequests).toHaveLength(7);
        expect(gateway.chatRequests[0].body).toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[0].body).toContain("[Image #1]");
        expect(gateway.chatRequests[3].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[3].body).not.toContain('"name":"vision"');
        expect(gateway.chatRequests[3].body).not.toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[3].body).not.toContain('"toolName":"vision"');
        expect(gateway.chatRequests[3].body).not.toContain("first image evidence");
        expect(gateway.chatRequests[3].body).toContain('"type":"file"');
        expect(gateway.chatRequests[4].headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        expect(gateway.chatRequests[4].body).toContain('"name":"vision"');
        expect(gateway.chatRequests[4].body).not.toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[4].body).toContain("[Image #1]");
        expect(gateway.chatRequests[4].body).toContain("[Image #2]");
        expect(gateway.chatRequests[4].body).not.toContain('"type":"file"');
        expect(gateway.chatRequests[4].body).not.toContain(fixture.imagePath);
        expect(gateway.chatRequests[4].body).not.toContain(secondImagePath);
        expect(gateway.chatRequests[5].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[5].body).toContain('"type":"file"');
        expect(gateway.chatRequests[6].body).toContain("second image evidence");
        expect(gateway.chatRequests[6].body).not.toContain('"type":"file"');

        const detail = await runFx(
          ["session", "--id", firstJson.session_id, "--json"],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        expect(detail.code).toBe(0);
        expect(detail.stderr).toBe("");
        const persisted = JSON.stringify(JSON.parse(detail.stdout));
        expect(persisted).toContain('"name":"vision"');
        expect(persisted).toContain("first image evidence");
        expect(persisted).toContain("second image evidence");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "legacy zero image ids repair through durable resume and remain readable after model switch",
    async () => {
      const root = createIsolatedRoot();
      const legacyPaths = [
        "legacy-first.png",
        "legacy-second.png",
        "legacy-valid-three.png",
        "legacy-nine.png",
      ].map((name) => join(root.workspace, name)) as [string, string, string, string];
      for (const imagePath of legacyPaths) copyFileSync(IMAGE_PATH, imagePath);
      writeFileSync(
        legacyPaths[0],
        Buffer.concat([readFileSync(legacyPaths[0]), Buffer.from("legacy-first-image")]),
      );
      writeFileSync(
        legacyPaths[1],
        Buffer.concat([readFileSync(legacyPaths[1]), Buffer.from("legacy-second-image")]),
      );
      const firstPayload = readFileSync(legacyPaths[0]).toString("base64");
      const secondPayload = readFileSync(legacyPaths[1]).toString("base64");
      const newImagePath = join(root.workspace, "new-image.png");
      copyFileSync(IMAGE_PATH, newImagePath);
      const sessionId = "legacy-zero-image-ids";
      writeLegacyZeroImageSession(root, sessionId, legacyPaths);

      const gateway = startImageGateway([
        sseText("legacy native replay completed"),
        sseToolCall("vision", { image_ids: [2], focus: "reread second repaired legacy image" }, "vision_legacy"),
        sseText(visionResult(2, "second repaired legacy evidence")),
        sseText("legacy text reread completed"),
      ]);
      try {
        const native = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            sessionId,
            "--image",
            newImagePath,
            "Replay the legacy images and inspect the new image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GEMINI_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const nativeJson = parseFxJson(native);
        expect(nativeJson.session_id).toBe(sessionId);
        expect(nativeJson.output).toContain("legacy native replay completed");
        expect(nativeJson.tool_calls).toHaveLength(0);
        expect(gateway.chatRequests).toHaveLength(1);
        expect(gateway.chatRequests[0].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[0].body).not.toContain('"name":"vision"');
        expect(gateway.chatRequests[0].body).not.toContain('"toolChoice":{"type":"required"}');
        expect(filePartCount(gateway.chatRequests[0].body)).toBe(5);
        expect(gateway.chatRequests[0].body).toContain("Legacy first image: [Image #1]");
        expect(gateway.chatRequests[0].body).toContain("Legacy second image: [Image #2]");
        expect(gateway.chatRequests[0].body).toContain(firstPayload);
        expect(gateway.chatRequests[0].body).toContain(secondPayload);

        const detail = await runFx(
          ["session", "--id", sessionId, "--json"],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        expect(detail.code).toBe(0);
        expect(detail.stderr).toBe("");
        const persisted = JSON.stringify(JSON.parse(detail.stdout));
        expect(persisted).toContain("Legacy first image: [Image #1]");
        expect(persisted).toContain("Legacy second image: [Image #2]");

        const reread = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            sessionId,
            "Reread only the second repaired legacy image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const rereadJson = parseFxJson(reread);
        expect(rereadJson.session_id).toBe(sessionId);
        expect(rereadJson.output).toContain("legacy text reread completed");
        expect(withoutCallDetails(rereadJson.tool_calls)).toContainEqual({ name: "vision", status: "success" });

        expect(gateway.chatRequests).toHaveLength(4);
        const textRequest = gateway.chatRequests[1];
        expect(textRequest.headers.get("ai-language-model-id")).toBe(GLM_MODEL);
        expect(textRequest.body).toContain('"name":"vision"');
        expect(textRequest.body).toContain("[Image #1]");
        expect(textRequest.body).toContain("[Image #2]");
        expect(textRequest.body).toContain("[Image #3]");
        expect(textRequest.body).toContain("[Image #9]");
        expect(textRequest.body).toContain("[Image #10]");
        expect(filePartCount(textRequest.body)).toBe(0);
        for (const imagePath of [...legacyPaths, newImagePath]) {
          expect(textRequest.body).not.toContain(imagePath);
        }
        expect(gateway.chatRequests[2].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(filePartCount(gateway.chatRequests[2].body)).toBe(1);
        expect(gateway.chatRequests[2].body).toContain(secondPayload);
        expect(gateway.chatRequests[2].body).not.toContain(firstPayload);
        expect(gateway.chatRequests[3].body).toContain("second repaired legacy evidence");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "empty successful Vision provider output is invalid and permits one recovery request",
    async () => {
      const root = createIsolatedRoot();
      // The empty response is served twice because a structurally invalid successful
      // response earns one internal retry before Vision reports the failure.
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "inspect" }, "vision_empty"),
        sseText(JSON.stringify({ images: [] })),
        sseText(JSON.stringify({ images: [] })),
        sseText("recovered after invalid Vision result"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--no-color",
            "--image",
            workspaceImage(root),
            "Inspect the image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("recovered after invalid Vision result");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "error" });
        expect(result.stderr).toBe("Inspecting images\n");
        expect(gateway.chatRequests).toHaveLength(4);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[2].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[2].body).toBe(gateway.chatRequests[1].body);
        const resultText = toolResultText(gateway.chatRequests[3].body, "vision_empty");
        expect(resultText).toContain('"code":"provider_response_invalid"');
        expect(resultText).toContain('"retryable":true');
        expect(resultText).toContain("Try a later explicit Vision call");
        expect(resultText).not.toContain("missing_provider_record");
        expect(gateway.chatRequests[3].body).not.toContain("Vision is unavailable right now");
        expect(gateway.chatRequests[3].body).not.toContain(
          "None of the requested images were read by Vision.",
        );
        expect(gateway.chatRequests[3].body).not.toContain(
          '"toolChoice":{"type":"required"}',
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "malformed Vision provider output retries once before reporting parser failure",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "inspect" }, "vision_malformed"),
        sseText("not json at all"),
        sseText("still not json"),
        sseText("recovered after malformed Vision result"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--no-color",
            "--image",
            workspaceImage(root),
            "Inspect the image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("recovered after malformed Vision result");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "error" });
        expect(gateway.chatRequests).toHaveLength(4);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[2].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[2].body).toBe(gateway.chatRequests[1].body);
        const resultText = toolResultText(
          gateway.chatRequests[3].body,
          "vision_malformed",
        );
        expect(resultText).toContain('"code":"provider_response_invalid"');
        expect(resultText).toContain('"retryable":true');
        expect(resultText).not.toContain("missing_provider_record");
        expect(gateway.chatRequests[3].body).not.toContain(
          '"toolChoice":{"type":"required"}',
        );
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "one malformed Vision provider response is retried and recovers the same image",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "inspect" }, "vision_retry"),
        sseText("not json at all"),
        sseText(VISION_RESULT),
        sseText("recovered without re-uploading the image"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--no-color",
            "--image",
            workspaceImage(root),
            "Inspect the image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("recovered without re-uploading the image");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "success" });
        expect(result.stderr).toBe("Inspecting images\n");
        expect(gateway.chatRequests).toHaveLength(4);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(gateway.chatRequests[2].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(filePartCount(gateway.chatRequests[1].body)).toBe(1);
        expect(filePartCount(gateway.chatRequests[2].body)).toBe(1);
        expectVisionResponseFormat(gateway.chatRequests[1].body, 1);
        expectVisionResponseFormat(gateway.chatRequests[2].body, 1);
        expect(gateway.chatRequests[1].body).not.toContain("Return only strict JSON");
        expect(gateway.chatRequests[1].body).not.toContain("Do not wrap the JSON");
        expect(JSON.parse(gateway.chatRequests[0].body).responseFormat).toBeUndefined();
        expect(JSON.parse(gateway.chatRequests[3].body).responseFormat).toBeUndefined();
        // Byte-identical retry payload: same verified snapshot, ids, focus, and batch.
        expect(gateway.chatRequests[2].body).toBe(gateway.chatRequests[1].body);
        expect(gateway.chatRequests[3].body).toContain("FX LOGO");
        expect(gateway.chatRequests[3].body).not.toContain("provider_response_invalid");
        expect(gateway.chatRequests[3].body).not.toContain("missing_provider_record");
        expect(gateway.chatRequests[3].body).not.toContain(IMAGE_PATH);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "one-of-two provider omission preserves evidence without retrying the batch",
    async () => {
      const root = createIsolatedRoot();
      const imagePaths = [1, 2].map((id) => {
        const imagePath = join(root.workspace, `omission-${id}.png`);
        copyFileSync(IMAGE_PATH, imagePath);
        return imagePath;
      });
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { image_ids: [1, 2], focus: "inspect both" },
          "vision_provider_omission",
        ),
        sseText(visionResult(1, "retained provider evidence")),
        sseText("continued with retained provider evidence"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--no-color",
            "--image",
            imagePaths[0],
            "--image",
            imagePaths[1],
            "Inspect both images.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("continued with retained provider evidence");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "success" });
        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[1].headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        expect(filePartCount(gateway.chatRequests[1].body)).toBe(2);
        expectVisionResponseFormat(gateway.chatRequests[1].body, 2);
        const visionResult = parseToolResultJson(
          toolResultText(gateway.chatRequests[2].body, "vision_provider_omission"),
        ) as {
          images: Array<{
            image_id: number;
            status: string;
            summary?: string;
            error?: { code?: string };
          }>;
        };
        expect(visionResult.images).toHaveLength(2);
        expect(visionResult.images[0]).toMatchObject({
          image_id: 1,
          status: "ok",
          summary: "retained provider evidence",
        });
        expect(visionResult.images[1]).toMatchObject({
          image_id: 2,
          status: "failed",
          error: { code: "missing_provider_record" },
        });
        expect(
          visionResult.images.filter(
            (image) => image.error?.code === "missing_provider_record",
          ),
        ).toHaveLength(1);
        for (const imagePath of imagePaths) {
          expect(gateway.chatRequests[2].body).not.toContain(imagePath);
        }
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "one corrupt image does not block its healthy sibling from Vision",
    async () => {
      const root = createIsolatedRoot();
      // Twenty prompt images only an older fx's session file holds; one is
      // damaged before the session converts on its next open.
      const [sessionId] = copyV1Fixture(root.home, "many-images", 1, root.workspace) as [string];
      damageFirstV1Image(root.home, sessionId);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1, 2], focus: "inspect both" }, "vision_partial"),
        sseText(visionBatchResult([2])),
        sseText("mixed-result recovery completed"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            sessionId,
            "Inspect both saved images.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("mixed-result recovery completed");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "success" });
        expect(gateway.chatRequests).toHaveLength(3);
        expect(filePartCount(gateway.chatRequests[1].body)).toBe(1);
        expect(gateway.chatRequests[1].body).toContain("image_id=2");
        expect(gateway.chatRequests[1].body).not.toContain("image_id=1");
        const visionResult = parseToolResultJson(
          toolResultText(gateway.chatRequests[2].body, "vision_partial"),
        ) as {
          images: Array<{
            image_id: number;
            status: string;
            summary?: string;
            error?: { code?: string };
          }>;
        };
        expect(visionResult.images.map((image) => image.image_id)).toEqual([1, 2]);
        expect(visionResult.images[0]).toMatchObject({
          image_id: 1,
          status: "failed",
          error: { code: "image_unavailable" },
        });
        expect(visionResult.images[1]).toMatchObject({
          image_id: 2,
          status: "ok",
          summary: "summary-2",
        });
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "one corrupt first-batch image keeps twenty-image provider batches at seven eight four",
    async () => {
      const root = createIsolatedRoot();
      // Twenty prompt images only an older fx's session file holds; one is
      // damaged before the session converts on its next open.
      const [sessionId] = copyV1Fixture(root.home, "many-images", 1, root.workspace) as [string];
      damageFirstV1Image(root.home, sessionId);
      const allIds = Array.from({ length: 20 }, (_, index) => index + 1);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: allIds, focus: "inspect all" }, "vision_partial_twenty"),
        sseText(visionBatchResult(allIds.slice(1, 8))),
        sseText(visionBatchResult(allIds.slice(8, 16))),
        sseText(visionBatchResult(allIds.slice(16))),
        sseText("twenty-image mixed-result recovery completed"),
      ]);
      try {
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-color",
            "--resume",
            sessionId,
            "Inspect all saved images.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("twenty-image mixed-result recovery completed");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "success" });
        expect(gateway.chatRequests).toHaveLength(5);
        expect(filePartCount(gateway.chatRequests[1].body)).toBe(7);
        expect(filePartCount(gateway.chatRequests[2].body)).toBe(8);
        expect(filePartCount(gateway.chatRequests[3].body)).toBe(4);
        expect(gateway.chatRequests[1].body).not.toContain("image_id=1");
        expect(gateway.chatRequests[1].body).toContain("image_id=8");
        expect(gateway.chatRequests[2].body).toContain("image_id=9");
        expect(gateway.chatRequests[3].body).toContain("image_id=17");
        const visionResult = parseToolResultJson(
          toolResultText(gateway.chatRequests[4].body, "vision_partial_twenty"),
        ) as {
          images: Array<{
            image_id: number;
            status: string;
            summary?: string;
            error?: { code?: string };
          }>;
        };
        expect(visionResult.images.map((image) => image.image_id)).toEqual(allIds);
        expect(visionResult.images[0]).toMatchObject({
          image_id: 1,
          status: "failed",
          error: { code: "image_unavailable" },
        });
        expect(visionResult.images.slice(1).every((image) => image.status === "ok")).toBe(
          true,
        );
        expect(visionResult.images[19]).toMatchObject({
          image_id: 20,
          summary: "summary-20",
        });
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "twenty text-only images use sequential Vision provider batches of eight eight and four",
    async () => {
      const root = createIsolatedRoot();
      const imagePaths = Array.from({ length: 20 }, (_, index) => {
        const imagePath = join(root.workspace, `image-${index + 1}.png`);
        copyFileSync(IMAGE_PATH, imagePath);
        return imagePath;
      });
      const allIds = Array.from({ length: 20 }, (_, index) => index + 1);
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: allIds, focus: "inspect all images" }, "vision_twenty"),
        sseText(visionBatchResult(allIds.slice(0, 8))),
        sseText(visionBatchResult(allIds.slice(8, 16))),
        sseText(visionBatchResult(allIds.slice(16))),
        sseText("twenty image answer"),
      ]);
      try {
        const imageArgs = imagePaths.flatMap((imagePath) => ["--image", imagePath]);
        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--no-color",
            ...imageArgs,
            "Inspect every attached image.",
          ],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, GLM_MODEL),
            timeoutMs: TIMEOUT,
          },
        );
        const json = parseFxJson(result);
        expect(json.output).toContain("twenty image answer");
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "vision", status: "success" });
        expect(gateway.chatRequests).toHaveLength(5);
        expect(gateway.chatRequests[0].body).toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[0].body).toContain("[Image #20]");
        expect(filePartCount(gateway.chatRequests[0].body)).toBe(0);
        expect(filePartCount(gateway.chatRequests[1].body)).toBe(8);
        expect(filePartCount(gateway.chatRequests[2].body)).toBe(8);
        expect(filePartCount(gateway.chatRequests[3].body)).toBe(4);
        for (const request of gateway.chatRequests.slice(1, 4)) {
          expect(request.headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
        }
        const finalBody = gateway.chatRequests[4].body;
        expect(finalBody.indexOf("summary-1")).toBeLessThan(finalBody.indexOf("summary-20"));
        expect(filePartCount(finalBody)).toBe(0);
        for (const imagePath of imagePaths) expect(finalBody).not.toContain(imagePath);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux @ home image path attaches and completes the Vision flow",
    async () => {
      const root = createIsolatedRoot();
      const desktop = join(root.home, "Desktop");
      mkdirSync(desktop, { recursive: true });
      const imagePath = join(desktop, "test.png");
      writeMarkedImage(imagePath, "TMUX_AT_HOME_IMAGE");
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", permission: {} }),
      );
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "inspect test image" }, "vision_at_home"),
        sseText(visionResult(1, "@ home image evidence")),
        sseText("@ home image flow complete"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "ask",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendLiteral("@~/Desktop/test.png");
        await session.waitForText("~/Desktop/test.png", TIMEOUT);
        await session.sendKeys("Tab");
        await session.sendLiteral(" look at this image");
        await session.sendKeys("Enter");

        await session.waitForText("Would you like to allow this action?", TIMEOUT);
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForText("@ home image flow complete", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[0]!.body).toContain("[Image #1]");
        expect(gateway.chatRequests[0]!.body).toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[1]!.body).toContain('"type":"file"');
        expect(gateway.chatRequests[2]!.body).toContain("@ home image evidence");
        for (const request of gateway.chatRequests) {
          expect(request.body).not.toContain(imagePath);
          expect(request.body).not.toContain("~/Desktop/test.png");
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux preserves unresolved image-looking paths as prompt text",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startImageGateway([sseText("unresolved path remained prompt text")]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        const prompt = "Explain why ~other/test.png is not a supported home path.";
        await session.sendText(prompt);
        await session.waitForText("unresolved path remained prompt text", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        expect(gateway.chatRequests).toHaveLength(1);
        expect(lastUserText(gateway.chatRequests[0]!.body)).toBe(prompt);
        expect(filePartCount(gateway.chatRequests[0]!.body)).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision approval names the canonical image",
    async () => {
      const root = createIsolatedRoot();
      const desktop = join(root.home, "Desktop");
      mkdirSync(desktop, { recursive: true });
      const imagePath = join(desktop, "test.png");
      writeMarkedImage(imagePath, "TMUX_PATH_SOURCE_APPROVAL");
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", permission: {} }),
      );
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { paths: ["~/Desktop/test.png"], focus: "inspect the approved image path" },
          "vision_path_approval",
        ),
        sseText(visionResult(1, "approved path evidence")),
        sseText("path approval flow complete"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "ask",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText("Inspect the requested Desktop image.");
        await session.waitForText("Would you like to allow this action?", TIMEOUT);
        await session.waitForText(imagePath, TIMEOUT);
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForText("path approval flow complete", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[0]!.body).toContain('"paths":{"type":"array"');
        expect(gateway.chatRequests[0]!.body).not.toContain('"toolChoice":{"type":"required"}');
        expect(gateway.chatRequests[1]!.body).toContain('"type":"file"');
        expect(gateway.chatRequests[2]!.body).toContain("approved path evidence");
        for (const request of gateway.chatRequests) {
          expect(request.body).not.toContain(imagePath);
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision accepts hard-linked regular images",
    async () => {
      const root = createIsolatedRoot();
      const sourcePath = join(root.workspace, "source.png");
      const approvedPath = join(root.workspace, "approved.png");
      const payload = writeMarkedImage(sourcePath, "TMUX_HARD_LINKED_IMAGE");
      linkSync(sourcePath, approvedPath);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", permission: {} }),
      );
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { paths: ["approved.png"], focus: "inspect the hard-linked image" },
          "vision_hard_linked_path",
        ),
        sseText(visionResult(1, "hard-linked image evidence")),
        sseText("hard-linked image flow complete"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "ask",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText("Inspect the hard-linked image path.");
        await session.waitForText("Would you like to allow this action?", TIMEOUT);
        await session.waitForText(approvedPath, TIMEOUT);
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForText("hard-linked image flow complete", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        expect(gateway.chatRequests).toHaveLength(3);
        expect(filePartCount(gateway.chatRequests[1]!.body)).toBe(1);
        expect(gateway.chatRequests[1]!.body).toContain(payload);
        expect(gateway.chatRequests[2]!.body).toContain("hard-linked image evidence");
        for (const request of gateway.chatRequests) {
          expect(request.body).not.toContain(sourcePath);
          expect(request.body).not.toContain(approvedPath);
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision executes the canonical target approved by the user",
    async () => {
      const root = createIsolatedRoot();
      const targetA = join(root.workspace, "target-a.png");
      const targetB = join(root.workspace, "target-b.png");
      const approvedPath = join(root.workspace, "approved.png");
      const payloadA = writeMarkedImage(targetA, "TMUX_APPROVED_TARGET_A");
      const payloadB = writeMarkedImage(targetB, "TMUX_RETARGETED_TARGET_B");
      symlinkSync(targetA, approvedPath);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", permission: {} }),
      );
      const gateway = startImageGateway([
        sseToolCall(
          "vision",
          { paths: ["approved.png"], focus: "inspect the approved image path" },
          "vision_bound_path",
        ),
        sseText(visionResult(1, "bound path evidence")),
        sseText("bound path flow complete"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "ask",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText("Inspect the approved image path.");
        await session.waitForText("Would you like to allow this action?", TIMEOUT);
        await session.waitForText(targetA, TIMEOUT);

        rmSync(approvedPath);
        symlinkSync(targetB, approvedPath);
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForText("bound path flow complete", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        expect(gateway.chatRequests).toHaveLength(3);
        expect(gateway.chatRequests[1]!.body).toContain(payloadA);
        expect(gateway.chatRequests[1]!.body).not.toContain(payloadB);
        for (const request of gateway.chatRequests) {
          expect(request.body).not.toContain(targetA);
          expect(request.body).not.toContain(targetB);
          expect(request.body).not.toContain(approvedPath);
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision rejects regular-file replacement of the approved canonical target",
    async () => {
      const root = createIsolatedRoot();
      const targetB = join(root.workspace, "target-b.png");
      const payloadB = writeMarkedImage(targetB, "TMUX_REPLACEMENT_TARGET_B");
      try {
        await expectChangedCanonicalVisionPathFailure(
          root,
          "canonical regular-file replacement handled",
          (targetPath) => renameSync(targetB, targetPath),
          payloadB,
          [targetB],
        );
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision rejects symlink replacement of the approved canonical target",
    async () => {
      const root = createIsolatedRoot();
      const targetB = join(root.workspace, "target-b.png");
      const payloadB = writeMarkedImage(targetB, "TMUX_SUBSTITUTED_TARGET_B");
      try {
        await expectChangedCanonicalVisionPathFailure(
          root,
          "canonical symlink replacement handled",
          (targetPath) => {
            rmSync(targetPath);
            symlinkSync(targetB, targetPath);
          },
          payloadB,
          [targetB],
        );
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision rejects FIFO replacement of the approved canonical target",
    async () => {
      const root = createIsolatedRoot();
      try {
        await expectChangedCanonicalVisionPathFailure(
          root,
          "canonical FIFO replacement handled",
          (targetPath) => {
            rmSync(targetPath);
            expect(spawnSync("mkfifo", [targetPath]).status).toBe(0);
          },
        );
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision returns directory failures to the model",
    async () => {
      const root = createIsolatedRoot();
      try {
        await expectNonRegularVisionPathFailure(
          root,
          ".",
          "directory path failure returned to model",
        );
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision returns FIFO failures without waiting for a peer",
    async () => {
      const root = createIsolatedRoot();
      const fifoPath = join(root.workspace, "image.fifo");
      try {
        expect(spawnSync("mkfifo", [fifoPath]).status).toBe(0);
        await expectNonRegularVisionPathFailure(
          root,
          "image.fifo",
          "FIFO path failure returned to model",
        );
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux path-source Vision returns Unix socket failures to the model",
    async () => {
      const root = createIsolatedRoot();
      const socketPath = join(root.workspace, "image.socket");
      const socketServer = createServer();
      try {
        await new Promise<void>((resolve, reject) => {
          socketServer.once("error", reject);
          socketServer.listen(socketPath, () => {
            socketServer.off("error", reject);
            resolve();
          });
        });
        await expectNonRegularVisionPathFailure(
          root,
          "image.socket",
          "Unix socket path failure returned to model",
        );
      } finally {
        if (socketServer.listening) {
          await new Promise<void>((resolve) => socketServer.close(() => resolve()));
        }
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux preserves typed permission feedback across a text-only Vision step",
    async () => {
      const root = createIsolatedRoot();
      const imagePath = join(root.workspace, "feedback.png");
      writeMarkedImage(imagePath, "TMUX_PERMISSION_FEEDBACK");
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", permission: {} }),
      );
      const feedback = "Do not modify any more files.";
      const rootRequest = "Inspect the image, then continue carefully.";
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "inspect feedback image" }, "vision_feedback"),
        sseText(visionResult(1, "permission feedback image evidence")),
        sseText("permission feedback preserved"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "ask",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText(`/image ${imagePath}`);
        await session.waitForText("attached image: feedback.png", TIMEOUT);
        await session.sendText(rootRequest);
        await session.waitForText("Would you like to allow this action?", TIMEOUT);
        await session.sendKeys("Tab");
        await session.waitForText("Yes, and tell fx what to do next", TIMEOUT);
        await session.sendLiteralText(feedback);
        await session.waitForText(`Yes, ${feedback}`, TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("permission feedback preserved", TIMEOUT);

        expect(gateway.chatRequests).toHaveLength(3);
        const selectedFollowup = gateway.chatRequests[2].body;
        expect(lastUserText(selectedFollowup)).toBe(feedback);
        expect(selectedFollowup.split("<available_images>")).toHaveLength(2);
        expect(selectedFollowup).toContain(rootRequest);
        expect(selectedFollowup).not.toContain(imagePath);

        const sessionIds = rootSessionIds(root.home);
        expect(sessionIds).toHaveLength(1);
        const events = savedText(root.home, sessionIds[0]!);
        expect(events).toContain(feedback);
        expect(events).not.toContain("<available_images>");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux shows ordinary Vision approval activity failure and exact outage tip",
    async () => {
      const root = createIsolatedRoot();
      const firstImagePath = join(root.workspace, "first.png");
      const secondImagePath = join(root.workspace, "second.png");
      const firstPayload = writeMarkedImage(firstImagePath, "TMUX_PERMISSION_A");
      const firstMutatedPath = join(root.workspace, "first-mutated.png");
      const firstMutatedPayload = writeMarkedImage(firstMutatedPath, "TMUX_PERMISSION_B");
      writeMarkedImage(secondImagePath, "TMUX_OUTAGE_A");
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", permission: {} }),
      );
      const gateway = startImageGateway([
        sseToolCall("vision", { image_ids: [1], focus: "inspect first" }, "vision_tmux_ok"),
        sseText(visionResult(1, "tmux image evidence")),
        sseText("tmux Vision completed"),
        sseToolCall("vision", { image_ids: [2], focus: "inspect second" }, "vision_tmux_outage"),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        sseText("tmux outage continued"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "ask",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        await session.sendText(`/image ${firstImagePath}`);
        await session.waitForText("attached image: first.png", TIMEOUT);
        await session.sendText("Inspect the first attached image.");
        const firstApproval = await session.waitForText(
          "Would you like to allow this action?",
          TIMEOUT,
        );
        expect(firstApproval).toContain("Inspecting images");
        writeFileSync(firstImagePath, readFileSync(firstMutatedPath));
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("tmux Vision completed", TIMEOUT);

        await session.sendText(`/image ${secondImagePath}`);
        await session.waitForText("attached image: second.png", TIMEOUT);
        await session.sendText("Inspect the second attached image.");
        const secondApproval = await session.waitForText(
          "Would you like to allow this action?",
          TIMEOUT,
        );
        expect(secondApproval).toContain("Inspecting images");
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("tmux outage continued", TIMEOUT);

        const scrollback = await session.captureFullScrollback();
        expect(scrollback).toContain("Inspected images");
        // The failed call is its group's line, with its reason after it.
        expect(scrollback).toContain("● Couldn't inspect images · Vision is unavailable right now");
        expect(scrollback).toContain(
          "Tip: This model doesn’t support OCR, and Vision is unavailable right now. Try switching to a vision-capable model.",
        );
        const outageResult = toolResultText(
          gateway.chatRequests.at(-1)!.body,
          "vision_tmux_outage",
        );
        expect(outageResult).toContain('"code":"vision_unavailable"');
        expect(outageResult).toContain("Retry later, change model or strategy");
        expect(gateway.chatRequests[1].body).toContain(firstPayload);
        expect(gateway.chatRequests[1].body).not.toContain(firstMutatedPayload);
        for (const request of gateway.chatRequests) {
          expect(request.body).not.toContain(firstImagePath);
          expect(request.body).not.toContain(firstMutatedPath);
          expect(request.body).not.toContain(secondImagePath);
          expect(request.body).not.toContain("data:image");
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "tmux resumed terminal session shows neither the Vision outage notice nor its marker, and its next request extends the last one",
    async () => {
      const root = createIsolatedRoot();
      copyFileSync(IMAGE_PATH, join(root.workspace, "logo.png"));
      const gateway = startImageGateway([
        sseToolCall("vision", { paths: ["logo.png"], focus: "describe the image" }, "vision_outage"),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        new Response("vision unavailable", { status: 502 }),
        sseText("Vision unavailable final answer"),
        sseText("answered in the resumed terminal"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      const launch = (cmd: string) =>
        TmuxSession.create({
          cmd,
          cwd: root.workspace,
          env: {
            ...fakeGatewayEnv(root, gateway, GLM_MODEL),
            FX_PERMISSION_MODE: "auto",
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          stderrPath,
          width: 140,
          height: 50,
        });
      let session: TmuxSession | null = null;
      try {
        session = await launch(shellQuote(FX_BIN));
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText("Describe the logo file in this folder.");
        const live = await session.waitForReplyAndTurnEnd("Vision unavailable final answer", TIMEOUT);
        // fx sent the notice to the model on its own; the user never saw it.
        expect(live).not.toContain("None of the requested images were read");
        const turnEnd = gateway.chatRequests.length - 1;
        expect(gateway.chatRequests[turnEnd].body).toContain(VISION_OUTAGE_NOTICE);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;

        session = await launch(`${shellQuote(FX_BIN)} --resume last`);
        await session.waitForComposer(TIMEOUT);
        const screen = await session.waitForText("Vision unavailable final answer", TIMEOUT);
        expect(screen).not.toContain("None of the requested images were read");
        expect(screen).not.toContain("fx_recovery_prompt");

        await session.sendKeys("C-o");
        const full = await session.waitForPane(
          (pane) => pane.includes("esc close · pgup/pgdn scroll"),
          TIMEOUT,
        );
        expect(full).toContain("Describe the logo file in this folder.");
        expect(full).toContain("Vision unavailable final answer");
        expect(full).not.toContain("None of the requested images were read");
        expect(full).not.toContain("fx_recovery_prompt");
        await session.sendKeys("Escape");
        await session.waitForComposer(TIMEOUT);

        await session.sendText("And once more.");
        await session.waitForReplyAndTurnEnd("answered in the resumed terminal", TIMEOUT);
        expect(gateway.chatRequests).toHaveLength(turnEnd + 2);
        expectNextRequestExtends(gateway.chatRequests[turnEnd].body, gateway.chatRequests[turnEnd + 1].body);
        const scrollback = await session.captureFullScrollback();
        expect(scrollback).not.toContain("None of the requested images were read");
        expect(scrollback).not.toContain("fx_recovery_prompt");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 4,
  );
});

for (const sourceChange of ["removed", "changed"] as const) {
  test(`a failed turn keeps its captured image when the source is ${sourceChange}`, async () => {
    const root = createIsolatedRoot();
    const input = join(root.workspace, "input.png");
    const original = writeMarkedImage(input, "ORIGINAL_RECOVERY_INPUT");
    const digest = createHash("sha256").update(Buffer.from(original, "base64")).digest("hex");
    const gateway = startImageGateway([
      sseText("INVALID_FINAL_WITHOUT_VISION"),
      sseToolCall("vision", { image_ids: [1], focus: "describe" }, "recover_vision"),
      sseText(VISION_RESULT),
      sseText("RECOVERY_IMAGE_COMPLETE"),
    ]);
    const options = { cwd: root.workspace, env: fakeGatewayEnv(root, gateway, GLM_MODEL), timeoutMs: TIMEOUT };
    try {
      const failed = await runFx(["ask", "--json", "--auto", "--image", input, "Describe the saved image."], options);
      expect(failed.code).toBe(1);
      expect(failed.stdout).toContain("RequiredVisionToolCallMissing");
      const id = JSON.parse(failed.stdout).session_id;
      // The failed turn keeps the captured image as its session's blob (D89).
      expectSavedBlob(root.home, id, original);
      if (sourceChange === "removed") rmSync(input);
      else writeMarkedImage(input, "REPLACEMENT_MUST_NOT_BE_USED");
      const resumed = await runFx(["ask", "--json", "--auto", "--resume", id, "Describe the saved image again."], options);
      expect(parseFxJson(resumed).output).toContain("RECOVERY_IMAGE_COMPLETE");
      expect(gateway.chatRequests).toHaveLength(4);
      const parts = nativeFileParts(gateway.chatRequests[2]!.body);
      expect(parts).toHaveLength(1);
      expect(createHash("sha256").update(Buffer.from(parts[0]!.data.data, "base64")).digest("hex")).toBe(digest);
      expect(savedText(root.home, id)).toContain(digest);
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);
}

test.skipIf(!tmuxAvailable())("TUI keeps a failed turn's image through a cold restart", async () => {
  const root = createIsolatedRoot();
  const input = join(root.workspace, "input.png");
  const original = writeMarkedImage(input, "TUI_RECOVERY_INPUT");
  const gateway = startImageGateway([
    sseText("INVALID_FINAL_WITHOUT_VISION"),
    sseToolCall("vision", { image_ids: [1], focus: "describe" }, "recover_vision"),
    sseText(VISION_RESULT),
    sseText("TUI_RECOVERY_IMAGE_COMPLETE"),
    sseToolCall("vision", { image_ids: [2], focus: "describe new image" }, "new_vision"),
    sseText(visionResult(2, "second image")),
    sseText("TUI_NEW_IMAGE_COMPLETE"),
  ]);
  let session: TmuxSession | null = null;
  const env = fakeGatewayEnv(root, gateway, GLM_MODEL);
  try {
    session = await TmuxSession.create({ cmd: shellQuote(FX_BIN), cwd: root.workspace, env, isolated: true, remainOnExit: true });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText(`/image ${input}`);
    await session.waitForText("attached image:", TIMEOUT);
    await session.sendText("Describe this image.");
    await session.waitForText("required vision tool call missing", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    const [id] = rootSessionIds(root.home) as [string];
    // The failed turn keeps the captured image as its session's blob (D89).
    expectSavedBlob(root.home, id, original);
    await session.sendText("/quit");
    await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
    expect(session.paneStatus().status).toBe(0);
    await session.kill();
    session = null;
    rmSync(input);
    session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${id}`, cwd: root.workspace, env, isolated: true, remainOnExit: true });
    await session.waitForStableComposer(TIMEOUT);
    // Nothing continues on its own (D54): a new prompt asks again.
    await session.sendText("Describe this image again.");
    await session.waitForReplyAndTurnEnd("TUI_RECOVERY_IMAGE_COMPLETE", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    expect(nativeFileParts(gateway.chatRequests[2]!.body)[0]!.data.data).toBe(original);
    writeMarkedImage(input, "NEW_IMAGE_AFTER_RECOVERY");
    await session.sendText(`/image ${input}`);
    await session.waitForText("attached image:", TIMEOUT);
    await session.sendText("Describe the new image.");
    await session.waitForText("TUI_NEW_IMAGE_COMPLETE", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("ImageSnapshotPathUnsafe");
    expect(scrollback).not.toContain("DuplicateImageId");
    expect(gateway.chatRequests).toHaveLength(7);
    await session.sendText("/quit");
    await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
    expect(session.paneStatus().status).toBe(0);
    expectSavedBlob(root.home, id, original);
  } finally {
    await session?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

describe("request size budget", () => {
  const SIZE_CAP_BYTES = 4_000_000;
  const SIZE_IMAGE_COUNT = 6;
  const SIZE_NOTICE = "not sent to keep the request under the provider's size limit";
  const SIZE_PROMPT = "Read img01.png through img06.png one at a time with read_file.";
  // Bodies AI Gateway returned on 2026-10-07 for a request over Claude's
  // limit, reduced to the fields fx reads.
  const gatewayFallbackBody = JSON.stringify({
    error: { message: "Bad Request", type: "AI_APICallError", param: { statusCode: 400 } },
    providerMetadata: {
      gateway: {
        routing: {
          resolvedProvider: "anthropic",
          modelAttempts: [
            {
              canonicalSlug: "anthropic/claude-haiku-4.5",
              success: false,
              providerAttempts: [
                { provider: "anthropic", success: false, error: "Payload Too Large", statusCode: 413 },
                { provider: "bedrock", success: false, error: "Input is too long.", statusCode: 400 },
                { provider: "vertexAnthropic", success: false, error: "Bad Request", statusCode: 400 },
              ],
            },
          ],
        },
      },
    },
  });
  const payloadTooLargeBody = JSON.stringify({
    error: { message: "Payload Too Large", type: "AI_APICallError", param: { statusCode: 413 } },
  });

  type SizeRequest = { body: string; images: string[]; tools: boolean; status: number };

  // Refuses every request over `cap`. By default each answer asks for the next
  // image with read_file; `describe` answers at once instead.
  function startSizeCappedGateway(
    rejection: { status: number; body: string },
    images: Map<string, string>,
    {
      cap = SIZE_CAP_BYTES,
      answer = "read",
      count = SIZE_IMAGE_COUNT,
      model = GEMINI_MODEL,
    }: { cap?: number; answer?: "read" | "describe"; count?: number; model?: string } = {},
  ) {
    const byData = new Map([...images].map(([name, data]) => [data, name]));
    const requests: SizeRequest[] = [];
    let issued = 0;
    const server = Bun.serve({
      port: 0,
      maxRequestBodySize: 64 * 1024 * 1024,
      async fetch(req) {
        const url = new URL(req.url);
        if (url.pathname === "/coding-agent/v1/models") {
          return Response.json({ data: [{ id: model, type: "language", tags: ["vision", "file-input", "tool-use"] }] });
        }
        if (req.method !== "POST") return new Response("not found", { status: 404 });
        const body = await req.text();
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
        const parsed = JSON.parse(body) as { tools?: unknown[] };
        const tools = Array.isArray(parsed.tools) && parsed.tools.length > 0;
        const carried = nativeFileParts(body).map((part) => byData.get(part.data.data) ?? "unknown");
        const status = body.length > cap ? rejection.status : 200;
        requests.push({ body, images: carried, tools, status });
        if (status !== 200) {
          return new Response(rejection.body, { status, headers: { "content-type": "application/json" } });
        }
        if (!tools) return sseText("Summary: the user asked fx to read six images.");
        if (answer === "describe") return sseText("done: described the images");
        if (issued < count) {
          issued += 1;
          return sseToolCall("read_file", { path: sizeImageName(issued) }, `call_img_${issued}`);
        }
        return sseText(`done: read ${count} images`);
      },
    });
    return {
      requests,
      env: (root: ReturnType<typeof createIsolatedRoot>) => ({
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-size-budget-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: `http://127.0.0.1:${server.port}`,
        FX_GATEWAY_CHAT_URL: `http://127.0.0.1:${server.port}/v4/ai/language-model`,
        FX_MODEL: model,
      }),
      stop() {
        server.stop(true);
      },
    };
  }

  function sizeImageName(index: number) {
    return `img${String(index).padStart(2, "0")}.png`;
  }

  // By default six images of about 1 MB of base64 each, distinct bytes per file.
  function writeSizeImages(workspace: string, count = SIZE_IMAGE_COUNT, bytes = 750_000) {
    const images = new Map<string, string>();
    for (let index = 1; index <= count; index++) {
      const png = paddedPng(solidPng(64, 64), bytes + index);
      writeFileSync(join(workspace, sizeImageName(index)), png);
      images.set(sizeImageName(index), png.toString("base64"));
    }
    return images;
  }

  for (const [label, rejection] of [
    ["a Gateway 400 hiding a provider 413", { status: 400, body: gatewayFallbackBody }],
    ["an HTTP 413", { status: 413, body: payloadTooLargeBody }],
  ] as const) {
    test(`${label} leaves out the oldest images instead of compacting`, async () => {
      const root = createIsolatedRoot();
      const images = writeSizeImages(root.workspace);
      const gateway = startSizeCappedGateway(rejection, images);
      try {
        const result = await runFx(["ask", "--json", "--auto", "--no-color", SIZE_PROMPT], {
          cwd: root.workspace,
          env: gateway.env(root),
          timeoutMs: TIMEOUT * 2,
        });
        const json = parseFxJson(result);
        expect(json.output).toContain(`done: read ${SIZE_IMAGE_COUNT} images`);

        const rejected = gateway.requests.filter((request) => request.status !== 200);
        expect(rejected).toHaveLength(1);
        // No summary request: the conversation was not compacted.
        expect(gateway.requests.every((request) => request.tools)).toBe(true);

        const rejectedIndex = gateway.requests.indexOf(rejected[0]!);
        const learnedLimit = Math.floor(rejected[0]!.body.length / 4) * 3;
        const after = gateway.requests.slice(rejectedIndex + 1);
        expect(after.length).toBeGreaterThan(0);
        for (const request of after) {
          expect(request.body.length).toBeLessThanOrEqual(learnedLimit);
          // Text history survives: the original prompt rides every request.
          expect(request.body).toContain(SIZE_PROMPT);
        }
        // The retry drops the oldest images and keeps the newest.
        expect(after[0]!.images).not.toContain("img01.png");
        expect(after[0]!.images).toContain(rejected[0]!.images.at(-1));
        expect(after[0]!.body).toContain(SIZE_NOTICE);
        expect(after[0]!.body).toMatch(/read_tool_result with (?:this )?handle/);
        expect(after.at(-1)!.images).toContain("img06.png");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    }, TIMEOUT * 3);
  }

  // The HTTP 413 case above, run with a model ID of `bytes` bytes. The learned
  // limit must survive that ID's length, so the retry after the 413 fits it.
  function modelIdOfBytes(bytes: number) {
    return `acme/${"m".repeat(bytes - "acme/".length)}`;
  }

  for (const bytes of [300, 1024]) {
    test(`an HTTP 413 for a ${bytes}-byte model ID leaves out the oldest images instead of compacting`, async () => {
      const model = modelIdOfBytes(bytes);
      expect(Buffer.byteLength(model)).toBe(bytes);
      const root = createIsolatedRoot();
      const images = writeSizeImages(root.workspace);
      const gateway = startSizeCappedGateway({ status: 413, body: payloadTooLargeBody }, images, { model });
      try {
        const result = await runFx(["ask", "--json", "--auto", "--no-color", SIZE_PROMPT], {
          cwd: root.workspace,
          env: gateway.env(root),
          timeoutMs: TIMEOUT * 2,
        });
        const json = parseFxJson(result);
        expect(json.output).toContain(`done: read ${SIZE_IMAGE_COUNT} images`);

        const rejected = gateway.requests.filter((request) => request.status !== 200);
        expect(rejected).toHaveLength(1);
        expect(gateway.requests.every((request) => request.tools)).toBe(true);

        const rejectedIndex = gateway.requests.indexOf(rejected[0]!);
        const learnedLimit = Math.floor(rejected[0]!.body.length / 4) * 3;
        const after = gateway.requests.slice(rejectedIndex + 1);
        expect(after.length).toBeGreaterThan(0);
        for (const request of after) {
          expect(request.body.length).toBeLessThanOrEqual(learnedLimit);
          expect(request.body).toContain(model);
        }
        expect(after[0]!.images).not.toContain("img01.png");
        expect(after[0]!.images).toContain(rejected[0]!.images.at(-1));
        expect(after[0]!.body).toContain(SIZE_NOTICE);
        expect(after.at(-1)!.images).toContain("img06.png");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    }, TIMEOUT * 3);
  }

  test("a session past its size limit leaves its oldest images out a block at a time", async () => {
    const root = createIsolatedRoot();
    // 24 images of about 40 KB of base64 against a 600 KB limit: the first
    // refusal teaches fx a limit of about 450 KB, which holds about ten of
    // them, and a block ends at a quarter of it, about three images.
    const count = 24;
    const images = writeSizeImages(root.workspace, count, 30_000);
    const gateway = startSizeCappedGateway({ status: 413, body: payloadTooLargeBody }, images, {
      cap: 600_000,
      count,
    });
    try {
      const result = await runFx(["ask", "--json", "--auto", "--no-color", "Read img01.png through img24.png one at a time with read_file."], {
        cwd: root.workspace,
        env: gateway.env(root),
        timeoutMs: TIMEOUT * 2,
      });
      const json = parseFxJson(result);
      expect(json.output).toContain(`done: read ${count} images`);

      const rejected = gateway.requests.filter((request) => request.status !== 200);
      expect(rejected).toHaveLength(1);
      const rejectedIndex = gateway.requests.indexOf(rejected[0]!);
      const learnedLimit = Math.floor(rejected[0]!.body.length / 4) * 3;
      const after = gateway.requests.slice(rejectedIndex + 1);
      expect(after.length).toBeGreaterThan(8);
      const oldestSent: string[] = [];
      for (const [index, request] of after.entries()) {
        expect(request.body.length).toBeLessThanOrEqual(learnedLimit);
        expect(request.body).toContain(SIZE_NOTICE);
        // The newest image read is always sent. A request carries every image
        // read before it, and the retry repeats the refused request.
        expect(request.images).toContain(sizeImageName(Math.min(count, rejectedIndex + index)));
        oldestSent.push(request.images[0]!);
      }
      // Leaving out one more image per request would change the oldest image
      // sent, and with it the cached prompt, on every request; a block at a
      // time changes it at most every other request.
      const changes = oldestSent.filter((name, index) => index > 0 && name !== oldestSent[index - 1]).length;
      expect(changes * 2).toBeLessThanOrEqual(after.length);
      // It never moves back to an image already left out.
      const order = oldestSent.map((name) => Number.parseInt(name.slice(3, 5), 10));
      for (let index = 1; index < order.length; index++) expect(order[index]!).toBeGreaterThanOrEqual(order[index - 1]!);
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  test("a size limit two retries can't reach still leaves out images instead of compacting", async () => {
    const root = createIsolatedRoot();
    const images = writeSizeImages(root.workspace);
    // Six images of about 1 MB in one prompt against a 1.5 MB limit: each
    // refusal lowers fx's limit by a quarter, so the request fits only after
    // a third refusal leaves out all but the newest image.
    const cap = 1_500_000;
    const gateway = startSizeCappedGateway({ status: 413, body: payloadTooLargeBody }, images, { cap, answer: "describe" });
    try {
      const imageArgs = [...images.keys()].flatMap((name) => ["--image", join(root.workspace, name)]);
      const result = await runFx(["ask", "--json", "--auto", "--no-color", ...imageArgs, "Describe these images."], {
        cwd: root.workspace,
        env: gateway.env(root),
        timeoutMs: TIMEOUT * 2,
      });
      const json = parseFxJson(result);
      expect(json.output).toContain("done: described the images");

      const rejected = gateway.requests.filter((request) => request.status !== 200);
      expect(rejected.length).toBeGreaterThan(2);
      // No summary request: the conversation was not compacted.
      expect(gateway.requests.every((request) => request.tools)).toBe(true);
      const accepted = gateway.requests.at(-1)!;
      expect(accepted.status).toBe(200);
      expect(accepted.body.length).toBeLessThanOrEqual(cap);
      expect(accepted.images).toEqual(["img06.png"]);
      expect(accepted.body).toContain(SIZE_NOTICE);
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);
});

describe("provider-scoped image limits", () => {
  const OPENAI_MODEL = "openai/gpt-5";
  const DEEPSEEK_FLASH_MODEL = "deepseek/deepseek-v4.1-flash";
  const ANTHROPIC_200K_MODEL = "anthropic/claude-haiku-4.5";
  const ANTHROPIC_1M_MODEL = "anthropic/claude-sonnet-4.6";
  const UNKNOWN_MODEL = "acme/unknown-vision-model";
  const IMAGE_LIMIT_NOTICE = "not sent to keep the request under the provider's image limit";
  const SIZE_LIMIT_NOTICE = "not sent to keep the request under the provider's size limit";
  const ANTHROPIC_CLIFF_NOTICE_RE = /this request permits at most (?:2000|3000) per side/;
  const UNKNOWN_CLIFF_NOTICE_RE = /this request permits at most 2000 per side/;
  const WITHHOLD_REASON_RE =
    /(?:withh|reject|limit|cap|cliff|dim|pixel|count|size|budget|evict|drop|cut|oversiz|refus|max_image|max_side|too_many|too_large|exceed)/i;

  function startLimitGateway(options: {
    model: string;
    contextWindow: number;
    respond: (index: number, body: string) => Response | Promise<Response>;
  }) {
    const requests: string[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      maxRequestBodySize: 64 * 1024 * 1024,
      async fetch(req) {
        const url = new URL(req.url);
        if (url.pathname === "/coding-agent/v1/models") {
          return Response.json({
            data: [{
              id: options.model,
              type: "language",
              tags: ["vision", "file-input", "tool-use"],
              context_window: options.contextWindow,
            }],
          });
        }
        if (req.method !== "POST") return new Response("not found", { status: 404 });
        const body = await req.text();
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
        const index = requests.length;
        requests.push(body);
        return options.respond(index, body);
      },
    });
    const baseUrl = `http://127.0.0.1:${server.port}`;
    return {
      requests,
      env(home: string, extra: Record<string, string | undefined> = {}) {
        return {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-image-limits-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: baseUrl,
          FX_GATEWAY_CHAT_URL: `${baseUrl}/v4/ai/language-model`,
          FX_TEST_GATEWAY_CHAT_URL: `${baseUrl}/v4/ai/language-model`,
          FX_TEST_GATEWAY_MODELS_URL: `${baseUrl}/coding-agent/v1/models`,
          FX_MODEL: options.model,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          ...extra,
        };
      },
      stop() {
        server.stop(true);
      },
    };
  }

  function writeDistinctPngs(dir: string, prefix: string, count: number, base: Buffer, padOffset = 0) {
    const names: string[] = [];
    const data: string[] = [];
    for (let index = 1; index <= count; index++) {
      const name = `${prefix}${String(index).padStart(3, "0")}.png`;
      const bytes = paddedPng(base, padOffset + index);
      writeFileSync(join(dir, name), bytes);
      names.push(name);
      data.push(bytes.toString("base64"));
    }
    return { names, data };
  }

  function readCalls(names: string[], prefix = "rf") {
    return sseToolCalls(
      names.map((path, index) => ({
        toolName: "read_file",
        toolCallId: `${prefix}_${index + 1}`,
        input: { path },
      })),
    );
  }

  function toolResultTextOf(body: string, callId: string): string {
    const part = promptParts(body).find((entry) => entry.type === "tool-result" && entry.toolCallId === callId);
    expect(part, `missing tool-result for ${callId}`).toBeDefined();
    const output = part!.output as { type?: string; value?: unknown };
    return output.type === "text" ? String(output.value ?? "") : textFromContent(output.value);
  }

  function expectImagesTrace(tracePath: string, expectedCount: number) {
    expect(existsSync(tracePath), `missing trace file ${tracePath}`).toBe(true);
    const lines = readFileSync(tracePath, "utf8")
      .split("\n")
      .filter((line) => line.includes("[images]"));
    const matchingTails = lines
      .map((line) => line.slice(line.indexOf("[images]") + "[images]".length))
      .filter((tail) => {
        const event = /\bevent=([^\s,;]+)/.exec(tail)?.[1];
        if (event === "vision_policy" || event === "image_fitted") return false;
        return [...tail.matchAll(/\breason=([^\s,;]+)/g)].some((m) => WITHHOLD_REASON_RE.test(m[1]!));
      });
    const counts = matchingTails.flatMap((tail) =>
      [...tail.matchAll(/\bcount=(\d+)\b/g)].map((m) => Number(m[1])),
    );
    const total = counts.reduce((sum, value) => sum + value, 0);
    expect(
      counts.includes(expectedCount) || total === expectedCount,
      `expected [images] trace line with explicit reason= and count=${expectedCount}, got:\n${lines.join("\n")}`,
    ).toBe(true);
  }

  function countMatches(haystack: string, pattern: RegExp): number {
    return (haystack.match(new RegExp(pattern.source, "g")) ?? []).length;
  }

  function providerImageRefusal() {
    return new Response(
      JSON.stringify({ error: { type: "invalid_request_error", message: "Unsupported image type: image/gif" } }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
  }

  test("OpenAI and Gemini send 21 oversized images unstripped while Anthropic and unknown models apply the 20-image cliff", async () => {
    const root = createIsolatedRoot();
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "wide_", 21, solidPng(3420, 2224));
      for (const scenario of [
        { model: OPENAI_MODEL, contextWindow: 400_000, expected: data, notices: 0, cliffRe: ANTHROPIC_CLIFF_NOTICE_RE },
        { model: GEMINI_MODEL, contextWindow: 1_000_000, expected: data, notices: 0, cliffRe: ANTHROPIC_CLIFF_NOTICE_RE },
        { model: ANTHROPIC_200K_MODEL, contextWindow: 200_000, expected: data.slice(1), notices: 1, cliffRe: ANTHROPIC_CLIFF_NOTICE_RE },
        { model: UNKNOWN_MODEL, contextWindow: 200_000, expected: data.slice(1), notices: 1, cliffRe: UNKNOWN_CLIFF_NOTICE_RE },
      ]) {
        const tracePath = join(root.root, `trace-${scenario.model.replaceAll("/", "-")}.log`);
        const gateway = startLimitGateway({
          model: scenario.model,
          contextWindow: scenario.contextWindow,
          respond: (index) => (index === 0 ? readCalls(names) : sseText("DONE")),
        });
        try {
          const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 21 frames."], {
            cwd: root.workspace,
            env: gateway.env(root.home, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "images" }),
            timeoutMs: TIMEOUT,
          });
          expect(parseFxJson(result).output).toContain("DONE");
          expect(gateway.requests).toHaveLength(2);
          const body = gateway.requests[1]!;
          const sent = nativeFileParts(body).map((part) => part.data.data);
          expect(sent, `${scenario.model} kept count`).toHaveLength(scenario.expected.length);
          expect(sent, `${scenario.model} kept bytes`).toEqual(scenario.expected);
          expect(countMatches(body, scenario.cliffRe), `${scenario.model} cliff notices`).toBe(scenario.notices);
          if (scenario.notices === 1) {
            expect(toolResultTextOf(body, "rf_1")).toMatch(scenario.cliffRe);
            expectImagesTrace(tracePath, 1);
          }
        } finally {
          gateway.stop();
        }
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  test("OpenAI, Gemini, and Anthropic above 200k context send 101 small images without hitting the 100-image cap", async () => {
    const root = createIsolatedRoot();
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "tiny_", 101, solidPng(64, 64));
      for (const scenario of [
        { model: OPENAI_MODEL, contextWindow: 400_000 },
        { model: GEMINI_MODEL, contextWindow: 1_000_000 },
        { model: ANTHROPIC_1M_MODEL, contextWindow: 1_000_000 },
      ]) {
        const gateway = startLimitGateway({
          model: scenario.model,
          contextWindow: scenario.contextWindow,
          respond: (index) => (index === 0 ? readCalls(names) : sseText("DONE")),
        });
        try {
          const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 101 images."], {
            cwd: root.workspace,
            env: gateway.env(root.home),
            timeoutMs: TIMEOUT,
          });
          expect(parseFxJson(result).output).toContain("DONE");
          expect(gateway.requests).toHaveLength(2);
          const body = gateway.requests[1]!;
          const sent = nativeFileParts(body).map((part) => part.data.data);
          expect(sent, `${scenario.model} 101 image count`).toHaveLength(data.length);
          expect(sent, `${scenario.model} 101 images`).toEqual(data);
          expect(body).not.toContain(IMAGE_LIMIT_NOTICE);
          expect(body).not.toContain(SIZE_LIMIT_NOTICE);
        } finally {
          gateway.stop();
        }
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  test("Anthropic at 200k context and unknown models cap 101 images with image-limit wording and trace it", async () => {
    const root = createIsolatedRoot();
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "cap_", 101, solidPng(64, 64));
      for (const model of [ANTHROPIC_200K_MODEL, UNKNOWN_MODEL]) {
        const tracePath = join(root.root, `trace-cap-${model.replaceAll("/", "-")}.log`);
        const gateway = startLimitGateway({
          model,
          contextWindow: 200_000,
          respond: (index) => (index === 0 ? readCalls(names) : sseText("DONE")),
        });
        try {
          const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 101 images."], {
            cwd: root.workspace,
            env: gateway.env(root.home, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "images" }),
            timeoutMs: TIMEOUT,
          });
          expect(parseFxJson(result).output).toContain("DONE");
          expect(gateway.requests).toHaveLength(2);
          const body = gateway.requests[1]!;
          const keptData = nativeFileParts(body).map((part) => part.data.data);
          const kept = keptData.length;
          expect(kept, `${model} kept count`).toBeGreaterThanOrEqual(75);
          expect(kept, `${model} kept count`).toBeLessThanOrEqual(100);
          expect(keptData, `${model} keeps newest images in chronological order`).toEqual(data.slice(101 - kept));
          expect(body, `${model} count-cap wording`).toContain(IMAGE_LIMIT_NOTICE);
          expect(body, `${model} must not cite size limit`).not.toContain(SIZE_LIMIT_NOTICE);
          expectImagesTrace(tracePath, 101 - kept);
        } finally {
          gateway.stop();
        }
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);
  test("refusing the 102nd image on OpenAI keeps all 101 previously accepted images", async () => {
    const root = createIsolatedRoot();
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "acc_", 101, solidPng(64, 64));
      writeFileSync(join(root.workspace, "bad.gif"), solidGif(16, 16, [1]));
      let gifRefused = false;
      const gateway = startLimitGateway({
        model: OPENAI_MODEL,
        contextWindow: 400_000,
        respond: (index, body) => {
          if (index === 0) return readCalls(names, "acc");
          if (index === 1) return sseToolCall("read_file", { path: "bad.gif" }, "acc_bad_gif");
          if (nativeFileParts(body).some((part) => part.mediaType === "image/gif")) {
            gifRefused = true;
            return providerImageRefusal();
          }
          return sseText("DONE");
        },
      });
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all images then bad.gif."], {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: TIMEOUT,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        expect(gifRefused).toBe(true);
        expect(gateway.requests).toHaveLength(4);
        const firstSent = nativeFileParts(gateway.requests[1]!).map((part) => part.data.data);
        expect(firstSent, "initial 101 PNGs accepted count").toHaveLength(data.length);
        expect(firstSent, "initial 101 PNGs accepted").toEqual(data);
        const retryBody = gateway.requests[3]!;
        const retryFiles = nativeFileParts(retryBody);
        expect(retryFiles.filter((part) => part.mediaType === "image/gif")).toEqual([]);
        const retrySent = retryFiles.map((part) => part.data.data);
        expect(retrySent, "all 101 accepted PNGs survive retry count").toHaveLength(data.length);
        expect(retrySent, "all 101 accepted PNGs survive retry").toEqual(data);
        expect(toolResultTextOf(retryBody, "acc_bad_gif")).toContain("not sent: the provider refused a request that carried it.");
      } finally {
        gateway.stop();
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  test("Anthropic filters a refused image before applying the 20-image cliff", async () => {
    const root = createIsolatedRoot();
    try {
      const normal = writeDistinctPngs(root.workspace, "norm_", 18, solidPng(64, 64));
      const wide = writeDistinctPngs(root.workspace, "wide_", 2, solidPng(3420, 2224), 100);
      writeFileSync(join(root.workspace, "bad.gif"), solidGif(16, 16, [1]));
      const validNames = [...normal.names, ...wide.names];
      const validData = [...normal.data, ...wide.data];
      let gifRefused = false;
      const gateway = startLimitGateway({
        model: ANTHROPIC_200K_MODEL,
        contextWindow: 200_000,
        respond: (index, body) => {
          if (index === 0) return readCalls(validNames, "ref");
          if (index === 1) return sseToolCall("read_file", { path: "bad.gif" }, "ref_bad_gif");
          if (nativeFileParts(body).some((part) => part.mediaType === "image/gif")) {
            gifRefused = true;
            return providerImageRefusal();
          }
          return sseText("DONE");
        },
      });
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read 20 images then bad.gif."], {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: TIMEOUT,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        expect(gifRefused).toBe(true);
        expect(gateway.requests).toHaveLength(4);
        const beforeRefusal = nativeFileParts(gateway.requests[1]!).map((part) => part.data.data);
        expect(beforeRefusal, "all 20 valid images sent before GIF").toEqual(validData);
        const retryBody = gateway.requests[3]!;
        const retryFiles = nativeFileParts(retryBody);
        expect(retryFiles.filter((part) => part.mediaType === "image/gif")).toEqual([]);
        const retrySent = retryFiles.map((part) => part.data.data);
        expect(retrySent, "all 20 valid images kept on retry count").toHaveLength(validData.length);
        expect(retrySent, "all 20 valid images kept on retry").toEqual(validData);
        expect(retryBody).not.toMatch(ANTHROPIC_CLIFF_NOTICE_RE);
      } finally {
        gateway.stop();
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  test("Anthropic with 18 normal and 3 oversized images drops only the oldest oversized image and traces it", async () => {
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace-18-3.log");
    try {
      const normal = writeDistinctPngs(root.workspace, "n_", 18, solidPng(64, 64));
      const wide = writeDistinctPngs(root.workspace, "w_", 3, solidPng(3420, 2224), 100);
      const allNames = [...normal.names, ...wide.names];
      const expectedData = [...normal.data, ...wide.data.slice(1)];
      const gateway = startLimitGateway({
        model: ANTHROPIC_200K_MODEL,
        contextWindow: 200_000,
        respond: (index) => (index === 0 ? readCalls(allNames, "mix") : sseText("DONE")),
      });
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 21 mixed images."], {
          cwd: root.workspace,
          env: gateway.env(root.home, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "images" }),
          timeoutMs: TIMEOUT,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        expect(gateway.requests).toHaveLength(2);
        const body = gateway.requests[1]!;
        const sent = nativeFileParts(body).map((part) => part.data.data);
        expect(sent, "18 normal + 2 newest oversized kept").toHaveLength(20);
        expect(sent).toEqual(expectedData);
        expect(sent).not.toContain(wide.data[0]);
        expect(countMatches(body, ANTHROPIC_CLIFF_NOTICE_RE)).toBe(1);
        expect(toolResultTextOf(body, "mix_19")).toMatch(ANTHROPIC_CLIFF_NOTICE_RE);
        expectImagesTrace(tracePath, 1);
      } finally {
        gateway.stop();
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  test("partial count-cap eviction emits each saved tool handle and attached image path once", async () => {
    const root = createIsolatedRoot();
    try {
      const { names } = writeDistinctPngs(root.workspace, "dedup_", 101, solidPng(64, 64));

      // Tool-result images
      let toolResult: { evicted: boolean; unique: number; total: number };
      const toolGateway = startLimitGateway({
        model: ANTHROPIC_200K_MODEL,
        contextWindow: 200_000,
        respond: (index) => (index === 0 ? readCalls(names, "dd") : sseText("DONE")),
      });
      try {
        const toolRun = await runFx(["ask", "--auto", "--json", "Read all 101 images."], {
          cwd: root.workspace,
          env: toolGateway.env(root.home),
          timeoutMs: TIMEOUT,
        });
        expect(parseFxJson(toolRun).output).toContain("DONE");
        const toolBody = toolGateway.requests[1]!;
        const handles = [...toolBody.matchAll(/image-result-[0-9a-f]+\.txt/g)].map((m) => m[0]);
        toolResult = {
          evicted: nativeFileParts(toolBody).length < 101,
          unique: new Set(handles).size,
          total: handles.length,
        };
      } finally {
        toolGateway.stop();
      }

      // User-attached --image files
      let attachmentResult: { evicted: boolean; unique: number; total: number };
      const userGateway = startLimitGateway({
        model: ANTHROPIC_200K_MODEL,
        contextWindow: 200_000,
        respond: () => sseText("DONE"),
      });
      try {
        const imageArgs = names.flatMap((name) => ["--image", join(root.workspace, name)]);
        const userRun = await runFx(["ask", "--auto", "--json", ...imageArgs, "Describe these images."], {
          cwd: root.workspace,
          env: userGateway.env(root.home),
          timeoutMs: TIMEOUT,
        });
        const sessionId = parseFxJson(userRun).session_id;
        expect(sessionId).toBeTruthy();
        const userBody = userGateway.requests[0]!;
        const blobPrefix = `${join(sessionDir(root.home, sessionId), "blobs")}/`;
        const escaped = blobPrefix.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
        const blobRefs = [...userBody.matchAll(new RegExp(`${escaped}[0-9a-f]{64}`, "g"))].map((m) => m[0]);
        attachmentResult = {
          evicted: nativeFileParts(userBody).length < 101,
          unique: new Set(blobRefs).size,
          total: blobRefs.length,
        };
      } finally {
        userGateway.stop();
      }

      expect({ tool: toolResult, attachment: attachmentResult }).toEqual({
        tool: { evicted: true, unique: 101, total: 101 },
        attachment: { evicted: true, unique: 101, total: 101 },
      });
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  test("truncated tool result with an image preserves Saved images line on resume while keeping artifact blob clean", async () => {
    // Keep under /tmp so the MCP owner Unix socket stays within macOS's 103-byte path limit.
    const root = realpathSync(mkdtempSync(join("/tmp", "fx-vr-mcp-")));
    const home = join(root, "home");
    const workspace = join(root, "ws");
    const pidPath = join(root, "mcp.pid");
    const serverScript = join(root, "mcp-big-shot.mjs");
    const pngBase64 = solidPng(64, 64).toString("base64");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission: {} }));
    writeFileSync(
      serverScript,
      [
        'import { writeFileSync } from "node:fs";',
        'import { createInterface } from "node:readline";',
        'writeFileSync(process.env.MCP_PID_FILE, String(process.pid));',
        `const png = ${JSON.stringify(pngBase64)};`,
        'const send = (msg) => process.stdout.write(JSON.stringify(msg) + "\\n");',
        'const rl = createInterface({ input: process.stdin });',
        'rl.on("line", (line) => {',
        '  if (!line.trim()) return;',
        '  const m = JSON.parse(line);',
        '  if (m.method === "server/discover") send({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: "unsupported" } });',
        '  else if (m.method === "initialize") send({ jsonrpc: "2.0", id: m.id, result: { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "fixture", version: "1.0.0" } } });',
        '  else if (m.method === "tools/list") send({ jsonrpc: "2.0", id: m.id, result: { tools: [{ name: "big_shot", description: "Return large text and an image", inputSchema: { type: "object", properties: { repeat: { type: "integer" } } } }] } });',
        '  else if (m.method === "tools/call") {',
        '    const repeat = Number(m.params?.arguments?.repeat ?? 160);',
        '    const payload = "TRUNC_IMAGE_TEXT_LINE\\n".repeat(repeat);',
        '    send({ jsonrpc: "2.0", id: m.id, result: { content: [{ type: "text", text: payload }, { type: "image", mimeType: "image/png", data: png }] } });',
        '  }',
        '});',
        'rl.on("close", () => process.exit(0));',
      ].join("\n"),
    );
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, serverScript],
            enabled: true,
            environment: { MCP_PID_FILE: pidPath },
          },
        },
      }),
    );
    const cases = [
      { label: "truncated_1k", repeat: 160, cap: 1024, expectTruncated: true },
      { label: "inline_6k", repeat: 280, cap: 16384, expectTruncated: false },
      { label: "truncated_6k", repeat: 560, cap: 6144, expectTruncated: true },
    ] as const;
    try {
      const actual: Record<string, Record<string, boolean>> = {};
      const expected: Record<string, Record<string, boolean>> = {};
      for (const spec of cases) {
        const payload = "TRUNC_IMAGE_TEXT_LINE\n".repeat(spec.repeat);
        const firstGateway = startLimitGateway({
          model: OPENAI_MODEL,
          contextWindow: 400_000,
          respond: (index) => {
            if (index === 0) return sseToolCall("toolbox", { open: "mcp_fixture_big_shot" }, `open_${spec.label}`);
            if (index === 1) return sseToolCall("toolbox", { run: "mcp_fixture_big_shot", arguments: { repeat: spec.repeat } }, `run_${spec.label}`);
            return sseText("SHOT_DONE");
          },
        });
        let sessionId = "";
        let liveToolText = "";
        try {
          const first = await runFx(
            ["ask", "--full-access", "--json", "--config", `max_tool_result_bytes=${spec.cap}`, `Take ${spec.label}.`],
            { cwd: workspace, env: firstGateway.env(home), timeoutMs: TIMEOUT * 2 },
          );
          const parsed = parseFxJson(first);
          expect(parsed.output).toContain("SHOT_DONE");
          sessionId = parsed.session_id;
          expect(firstGateway.requests).toHaveLength(3);
          liveToolText = toolResultTextOf(firstGateway.requests[2]!, `run_${spec.label}`);
        } finally {
          firstGateway.stop();
        }

        const logEntries = readFileSync(join(sessionDir(home, sessionId), "log.jsonl"), "utf8")
          .trim()
          .split("\n")
          .map((line) => JSON.parse(line) as { kind?: string; type?: string; data?: Record<string, unknown> });
        const savedResult = logEntries.find(
          (entry) => entry.kind === "item" && entry.type === "tool_result" && entry.data?.call_id === `run_${spec.label}`,
        );
        expect(savedResult, `missing tool_result for ${spec.label}`).toBeDefined();
        const artifactRef = String(savedResult!.data?.artifact_ref ?? "");
        expect(artifactRef).toMatch(/^result-[0-9a-f]+\.txt$/);
        const artifactHash = artifactRef.slice("result-".length, -".txt".length);
        const artifactBytes = readFileSync(join(sessionDir(home, sessionId), "blobs", artifactHash), "utf8");
        const preview = String(savedResult!.data?.preview ?? "");
        const toolImageHandle = String(savedResult!.data?.tool_image_handle ?? "");

        const secondGateway = startLimitGateway({
          model: OPENAI_MODEL,
          contextWindow: 400_000,
          respond: () => sseText("SHOT_RESUMED"),
        });
        let resumedToolText = "";
        try {
          const resumed = await runFx(
            ["ask", "--full-access", "--json", "--config", `max_tool_result_bytes=${spec.cap}`, "--resume", sessionId, `Summarize ${spec.label}.`],
            { cwd: workspace, env: secondGateway.env(home), timeoutMs: TIMEOUT * 2 },
          );
          expect(parseFxJson(resumed).output).toContain("SHOT_RESUMED");
          expect(secondGateway.requests).toHaveLength(1);
          resumedToolText = toolResultTextOf(secondGateway.requests[0]!, `run_${spec.label}`);
        } finally {
          secondGateway.stop();
        }

        // Saved images: is synthesized from tool_image_handle at request build time,
        // keeping both preview (<= 4096 B) and artifact blob clean while matching live on resume.
        actual[spec.label] = {
          liveHasSaved: liveToolText.includes("Saved images: image-result-"),
          liveTruncated: liveToolText.length < payload.length,
          artifactHasPayload: artifactBytes.includes(JSON.stringify(payload)),
          artifactClean: !artifactBytes.includes("Saved images:"),
          previewClean: !preview.includes("Saved images:"),
          previewBounded: preview.length <= 4096,
          hasToolImageHandle: /^image-result-[0-9a-f]+\.txt$/.test(toolImageHandle),
          resumedHasSaved: resumedToolText.includes("Saved images: image-result-"),
          resumedMatchesLive: resumedToolText === liveToolText,
        };
        expected[spec.label] = {
          liveHasSaved: true,
          liveTruncated: spec.expectTruncated,
          artifactHasPayload: true,
          artifactClean: true,
          previewClean: true,
          previewBounded: true,
          hasToolImageHandle: true,
          resumedHasSaved: true,
          resumedMatchesLive: true,
        };
      }
      expect(actual).toEqual(expected);
    } finally {
      if (existsSync(pidPath)) {
        const pid = Number(readFileSync(pidPath, "utf8").trim());
        if (Number.isInteger(pid) && pid > 1) {
          try { process.kill(pid, "SIGTERM"); } catch {}
        }
      }
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);

  test("DeepSeek sends 21 images at 2500x2500 without hitting the 20-image cliff", async () => {
    const root = createIsolatedRoot();
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "ds_", 21, solidPng(2500, 2500));
      const gateway = startLimitGateway({
        model: DEEPSEEK_FLASH_MODEL,
        contextWindow: 200_000,
        respond: (index) => (index === 0 ? readCalls(names, "ds") : sseText("DONE")),
      });
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 21 frames."], {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: TIMEOUT * 2,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        expect(gateway.requests).toHaveLength(2);
        const body = gateway.requests[1]!;
        const sent = nativeFileParts(body).map((part) => part.data.data);
        expect(sent, "DeepSeek 2500x2500 kept image count").toHaveLength(21);
        expect(sent, "DeepSeek 2500x2500 kept images").toEqual(data);
        expect(body).not.toMatch(/this request permits at most \d+ per side/);
        expect(body).not.toContain("not sent");
      } finally {
        gateway.stop();
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  test("DeepSeek applies the 15-image 4096px cliff for 14x5000, 15x5000, and 15x4096", async () => {
    const root = createIsolatedRoot();
    try {
      const ds5k = writeDistinctPngs(root.workspace, "ds5k_", 15, solidPng(5000, 5000));
      const ds4k = writeDistinctPngs(root.workspace, "ds4k_", 15, solidPng(4096, 4096));
      const runCase = async (names: string[], prefix: string) => {
        const gateway = startLimitGateway({
          model: DEEPSEEK_FLASH_MODEL,
          contextWindow: 200_000,
          respond: (index) => (index === 0 ? readCalls(names, prefix) : sseText("DONE")),
        });
        try {
          const result = await runFx(["ask", "--auto", "--json", "--no-save", `Read ${names.length} frames.`], {
            cwd: root.workspace,
            env: gateway.env(root.home),
            timeoutMs: TIMEOUT * 2,
          });
          expect(parseFxJson(result).output).toContain("DONE");
          expect(gateway.requests).toHaveLength(2);
          const body = gateway.requests[1]!;
          return { body, sent: nativeFileParts(body).map((part) => part.data.data) };
        } finally {
          gateway.stop();
        }
      };
      const fourteen5k = await runCase(ds5k.names.slice(0, 14), "d14");
      const fifteen5k = await runCase(ds5k.names, "d15");
      const fifteen4k = await runCase(ds4k.names, "d4k");
      expect({
        fourteen5kCount: fourteen5k.sent.length,
        fourteen5kExact: fourteen5k.sent.every((d, i) => d === ds5k.data[i]),
        fourteen5kNotSent: fourteen5k.body.includes("not sent"),
        fifteen5kCount: fifteen5k.sent.length,
        fifteen5kDroppedOldest: fifteen5k.sent.every((d, i) => d === ds5k.data[i + 1]),
        fifteen5kCliffNotice: /at most 4096 per side/.test(fifteen5k.body),
        fifteen4kCount: fifteen4k.sent.length,
        fifteen4kExact: fifteen4k.sent.every((d, i) => d === ds4k.data[i]),
        fifteen4kNotSent: fifteen4k.body.includes("not sent"),
      }).toEqual({
        fourteen5kCount: 14,
        fourteen5kExact: true,
        fourteen5kNotSent: false,
        fifteen5kCount: 14,
        fifteen5kDroppedOldest: true,
        fifteen5kCliffNotice: true,
        fifteen4kCount: 15,
        fifteen4kExact: true,
        fifteen4kNotSent: false,
      });
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);

  test("OpenAI and Gemini send 200 small images and OpenAI retains all 200 after a 201st refusal", async () => {
    const root = createIsolatedRoot();
    const arraysEqual = (left: string[], right: string[]) =>
      left.length === right.length && left.every((value, index) => value === right[index]);
    const batchSize = 50;
    const batches = 4;
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "many_", batchSize * batches, solidPng(64, 64));
      writeFileSync(join(root.workspace, "bad.gif"), solidGif(16, 16, [1]));

      let gifRefused = false;
      const openaiGateway = startLimitGateway({
        model: OPENAI_MODEL,
        contextWindow: 400_000,
        respond: (index, body) => {
          if (index < batches) {
            return readCalls(names.slice(index * batchSize, (index + 1) * batchSize), `oa${index + 1}`);
          }
          if (index === batches) return sseToolCall("read_file", { path: "bad.gif" }, "oa_bad_gif");
          if (nativeFileParts(body).some((part) => part.mediaType === "image/gif")) {
            gifRefused = true;
            return providerImageRefusal();
          }
          return sseText("DONE");
        },
      });
      let openaiSummary: {
        requests: number;
        beforeGifCount: number;
        beforeGifExact: boolean;
        beforeGifHasNotSent: boolean;
        gifRefused: boolean;
        retryGifCount: number;
        retryCount: number;
        retryExact: boolean;
        badGifRefusedNotice: boolean;
      };
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 200 images then bad.gif."], {
          cwd: root.workspace,
          env: openaiGateway.env(root.home),
          timeoutMs: TIMEOUT * 2,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        const beforeBody = openaiGateway.requests[batches] ?? "";
        const beforeSent = beforeBody ? nativeFileParts(beforeBody).map((part) => part.data.data) : [];
        const retryBody = openaiGateway.requests.at(-1) ?? "";
        const retryFiles = retryBody ? nativeFileParts(retryBody) : [];
        const retrySent = retryFiles.map((part) => part.data.data);
        openaiSummary = {
          requests: openaiGateway.requests.length,
          beforeGifCount: beforeSent.length,
          beforeGifExact: arraysEqual(beforeSent, data),
          beforeGifHasNotSent: beforeBody.includes("not sent"),
          gifRefused,
          retryGifCount: retryFiles.filter((part) => part.mediaType === "image/gif").length,
          retryCount: retrySent.length,
          retryExact: arraysEqual(retrySent, data),
          badGifRefusedNotice: retryBody.includes('"oa_bad_gif"') && toolResultTextOf(retryBody, "oa_bad_gif").includes(
            "not sent: the provider refused a request that carried it.",
          ),
        };
      } finally {
        openaiGateway.stop();
      }

      const geminiGateway = startLimitGateway({
        model: GEMINI_MODEL,
        contextWindow: 1_000_000,
        respond: (index) =>
          index < batches
            ? readCalls(names.slice(index * batchSize, (index + 1) * batchSize), `gm${index + 1}`)
            : sseText("DONE"),
      });
      let geminiSummary: { requests: number; count: number; exact: boolean; hasNotSent: boolean };
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read all 200 images."], {
          cwd: root.workspace,
          env: geminiGateway.env(root.home),
          timeoutMs: TIMEOUT * 2,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        const finalBody = geminiGateway.requests[batches] ?? "";
        const finalSent = finalBody ? nativeFileParts(finalBody).map((part) => part.data.data) : [];
        geminiSummary = {
          requests: geminiGateway.requests.length,
          count: finalSent.length,
          exact: arraysEqual(finalSent, data),
          hasNotSent: finalBody.includes("not sent"),
        };
      } finally {
        geminiGateway.stop();
      }

      expect({ openai: openaiSummary, gemini: geminiSummary }).toEqual({
        openai: {
          requests: batches + 3,
          beforeGifCount: 200,
          beforeGifExact: true,
          beforeGifHasNotSent: false,
          gifRefused: true,
          retryGifCount: 0,
          retryCount: 200,
          retryExact: true,
          badGifRefusedNotice: true,
        },
        gemini: {
          requests: batches + 1,
          count: 200,
          exact: true,
          hasNotSent: false,
        },
      });
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);

  test("Anthropic still rejects an 8001-pixel image and keeps 20 oversized images under the cliff", async () => {
    const root = createIsolatedRoot();
    try {
      const { names, data } = writeDistinctPngs(root.workspace, "ok_", 20, solidPng(3420, 2224));
      writeFileSync(join(root.workspace, "too_wide.png"), solidPng(8001, 2));
      const allNames = [...names, "too_wide.png"];
      const gateway = startLimitGateway({
        model: ANTHROPIC_200K_MODEL,
        contextWindow: 200_000,
        respond: (index) => (index === 0 ? readCalls(allNames, "ctrl") : sseText("DONE")),
      });
      try {
        const result = await runFx(["ask", "--auto", "--json", "--no-save", "Read 20 wide images and one too-wide image."], {
          cwd: root.workspace,
          env: gateway.env(root.home),
          timeoutMs: TIMEOUT,
        });
        expect(parseFxJson(result).output).toContain("DONE");
        expect(gateway.requests).toHaveLength(2);
        const body = gateway.requests[1]!;
        expect(toolResultTextOf(body, "ctrl_21")).toContain("exceeds 8000 pixels per side");
        expect(nativeFileParts(body).map((part) => part.data.data)).toEqual(data);
        expect(body).not.toMatch(ANTHROPIC_CLIFF_NOTICE_RE);
      } finally {
        gateway.stop();
      }
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);
});

// AI Gateway tells the main agent's requests from a subagent's by the agent
// trace headers, and a Vision request is the sending agent's too.
describe("vision: agent trace headers", () => {
  const SUB_MARK = "You are the subagent";
  const isVision = (body: string) => body.includes('"type":"file"');
  const traceOf = (headers: Headers) => ({
    session: headers.get("x-session-id"),
    trace: headers.get("x-ai-trace-id"),
    kind: headers.get("x-ai-trace-kind"),
    parent: headers.get("x-ai-parent-trace-id"),
  });
  const visionModels = {
    models: [
      { id: GEMINI_MODEL, type: "language", tags: ["vision", "file-input", "tool-use"] },
      { id: GLM_MODEL, type: "language", tags: ["tool-use"] },
    ],
  };
  const traceEnv = (root: ReturnType<typeof createIsolatedRoot>, gateway: { baseUrl: string; chatUrl: string }) => ({
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-vision-trace-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: GLM_MODEL,
    FX_PERMISSION_MODE: "full-access",
  });

  test("the main agent's Vision request names the main agent", async () => {
    const root = createIsolatedRoot();
    const gateway = startDynamicFakeGateway((body) => {
      if (isVision(body)) return sseText(visionResult(1, "FX LOGO"));
      if (body.includes('"main_vision"')) return sseText("MAIN_VISION_DONE");
      return sseToolCall("vision", { image_ids: [1], focus: "describe the image" }, "main_vision");
    }, visionModels);
    try {
      const result = await runFx(["ask", "--json", "--image", IMAGE_PATH, "Describe the attached image."], {
        cwd: root.workspace,
        env: traceEnv(root, gateway),
        timeoutMs: TIMEOUT,
      });
      const json = parseFxJson(result);
      expect(json.output).toContain("MAIN_VISION_DONE");
      const mainId = json.session_id as string;
      expect(mainId).toBeTruthy();
      const vision = gateway.requests.filter((request) => isVision(request.body));
      expect(vision).toHaveLength(1);
      expect(vision[0]!.headers.get("ai-language-model-id")).toBe(GEMINI_MODEL);
      expect(traceOf(vision[0]!.headers)).toEqual({ session: mainId, trace: mainId, kind: "main", parent: null });
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("the TUI's Vision requests name the main agent, and a hosted subagent with its parent", async () => {
    const root = createIsolatedRoot();
    copyFileSync(IMAGE_PATH, join(root.workspace, "logo.png"));
    // The child's first answer waits until the test has seen main's turn end,
    // so the child reads the image only after main stopped waiting for it.
    let releaseChild!: () => void;
    const childReleased = new Promise<void>((resolve) => { releaseChild = resolve; });
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isVision(body)) return sseText(visionResult(1, "FX LOGO"));
      if (body.includes(SUB_MARK)) {
        if (body.includes('"tui_child_vision"')) return sseText("TUI_CHILD_DONE");
        await childReleased;
        return sseToolCall("vision", { paths: ["logo.png"], focus: "describe the image" }, "tui_child_vision");
      }
      if (body.includes("TUI_VISION_DELEGATE")) {
        // The subagent runs in the background: main ends its turn, and the
        // child's report starts main's next one.
        if (body.includes("TUI_CHILD_DONE")) return sseText("TUI_DELEGATE_DONE");
        if (body.includes('"tui_delegate"')) return sseText("TUI_WAITING_FOR_CHILD");
        return sseToolCall("subagent", { request: { action: "message", agent: "worker", message: "Describe logo.png." } }, "tui_delegate");
      }
      if (body.includes('"tui_main_vision"')) return sseText("TUI_MAIN_VISION_DONE");
      return sseToolCall("vision", { paths: ["logo.png"], focus: "describe the image" }, "tui_main_vision");
    }, visionModels);
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: { ...traceEnv(root, gateway), FX_AUTO_UPGRADE: "0", NO_COLOR: "1" },
        width: 120,
        height: 40,
      });
      await session.waitForPane(hasEmptyComposer, TIMEOUT);
      // No file name in the prompt: the composer would attach a named image, and
      // this turn reads the image through Vision's paths.
      await session.sendText("TUI_VISION_MAIN describe the workspace image");
      await session.waitForReplyAndTurnEnd("TUI_MAIN_VISION_DONE", TIMEOUT);
      await session.sendText("TUI_VISION_DELEGATE now");
      await session.waitForReplyAndTurnEnd("TUI_WAITING_FOR_CHILD", TIMEOUT);
      releaseChild();
      await session.waitForReplyAndTurnEnd("TUI_DELEGATE_DONE", TIMEOUT * 2);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("TUI_DELEGATE_DONE");
      expect(scrollback).not.toContain("Request failed");

      const mainTurn = gateway.requests.find((request) => !isVision(request.body) && !request.body.includes(SUB_MARK));
      const childTurn = gateway.requests.find((request) => request.body.includes(SUB_MARK));
      expect(mainTurn).toBeDefined();
      expect(childTurn).toBeDefined();
      const mainId = mainTurn!.headers.get("x-session-id");
      const childId = childTurn!.headers.get("x-session-id");
      expect(mainId).toBeTruthy();
      expect(childId).toBeTruthy();
      expect(childId).not.toBe(mainId);
      const vision = gateway.requests.filter((request) => isVision(request.body));
      expect(vision).toHaveLength(2);
      expect(traceOf(vision[0]!.headers)).toEqual({ session: mainId, trace: mainId, kind: "main", parent: null });
      expect(traceOf(vision[1]!.headers)).toEqual({ session: childId, trace: childId, kind: "subagent", parent: mainId });
    } finally {
      releaseChild();
      if (session) await session.kill();
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);

  test("a subagent's Vision request names the subagent and its parent", async () => {
    const root = createIsolatedRoot();
    copyFileSync(IMAGE_PATH, join(root.workspace, "logo.png"));
    const gateway = startDynamicFakeGateway((body) => {
      if (isVision(body)) return sseText(visionResult(1, "FX LOGO"));
      if (body.includes(SUB_MARK)) {
        if (body.includes('"child_vision"')) return sseText("CHILD_VISION_DONE");
        return sseToolCall("vision", { paths: ["logo.png"], focus: "describe the image" }, "child_vision");
      }
      if (body.includes('"main_delegate"')) return sseText("PARENT_DONE");
      return sseToolCall("subagent", { request: { action: "message", agent: "worker", message: "Describe logo.png." } }, "main_delegate");
    }, visionModels);
    try {
      const result = await runFx(["ask", "--json", "Delegate the image."], {
        cwd: root.workspace,
        env: traceEnv(root, gateway),
        timeoutMs: TIMEOUT * 2,
      });
      const json = parseFxJson(result);
      expect(json.output).toContain("PARENT_DONE");
      const mainId = json.session_id as string;
      expect(mainId).toBeTruthy();
      const childTurn = gateway.requests.find((request) => request.body.includes(SUB_MARK));
      expect(childTurn).toBeDefined();
      const childId = childTurn!.headers.get("x-session-id");
      expect(childId).toBeTruthy();
      expect(childId).not.toBe(mainId);
      const vision = gateway.requests.filter((request) => isVision(request.body));
      expect(vision).toHaveLength(1);
      expect(traceOf(vision[0]!.headers)).toEqual({ session: childId, trace: childId, kind: "subagent", parent: mainId });
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);
});

describe("vision permission deny and subagent fallback", () => {
  type GatewayReq = {
    model: string | null;
    tools: string[];
    toolChoice: { type?: string } | undefined;
    body: string;
  };

  class WatchProxy {
    readonly tried: string[] = [];
    private readonly server: Server;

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
          socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        });
        socket.on("error", () => {});
      });
      await new Promise<void>((resolve) => proxy.server.listen(0, "127.0.0.1", resolve));
      return proxy;
    }

    get url(): string {
      return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
    }

    stop(): void {
      this.server.close();
    }
  }

  const cleanups: Array<() => void> = [];
  const activeProxies: WatchProxy[] = [];

  afterEach(() => {
    const proxies = activeProxies.splice(0);
    for (const fn of cleanups.splice(0).reverse()) fn();
    const leaked = proxies.flatMap((proxy) => proxy.tried);
    expect(leaked).toEqual([]);
  });

  function proxyEnv(proxy: WatchProxy): Record<string, string | undefined> {
    return {
      HTTP_PROXY: proxy.url,
      HTTPS_PROXY: proxy.url,
      http_proxy: undefined,
      https_proxy: undefined,
      ALL_PROXY: undefined,
      all_proxy: undefined,
      NO_PROXY: undefined,
      no_proxy: undefined,
    };
  }

  async function createFixture(
    settings: Record<string, unknown>,
    handler: (req: GatewayReq) => Response,
    options: { model?: string; profiles?: Record<string, Record<string, unknown>> } = {},
  ) {
    const home = realpathSync(createIsolatedTestHome());
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    const imagePath = join(workspace, "logo.png");
    mkdirSync(fxHome, { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true });
    copyFileSync(IMAGE_PATH, imagePath);
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify(settings), { mode: 0o600 });

    for (const [name, profile] of Object.entries(options.profiles ?? {})) {
      const dir = join(fxHome, "agents", name);
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "profile.json"), JSON.stringify(profile));
    }

    const proxy = await WatchProxy.start();
    activeProxies.push(proxy);
    const requests: GatewayReq[] = [];
    const gateway: ReturnType<typeof startDynamicFakeGateway> = startDynamicFakeGateway(
      (body) => {
        const parsed = JSON.parse(body) as {
          tools?: Array<{ name: string }>;
          toolChoice?: { type?: string };
        };
        const record: GatewayReq = {
          model: gateway.requests.at(-1)?.headers.get("ai-language-model-id") ?? null,
          tools: (parsed.tools ?? []).map((tool) => tool.name),
          toolChoice: parsed.toolChoice,
          body,
        };
        requests.push(record);
        return handler(record);
      },
      {
        models: [
          { id: GLM_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 },
          { id: GEMINI_MODEL, type: "language", tags: ["vision", "file-input", "tool-use"], context_window: 128_000 },
        ],
      },
    );

    cleanups.push(() => {
      gateway.stop();
      proxy.stop();
      cleanupIsolatedTestHome(home);
    });

    const envFor = (extra: Record<string, string | undefined> = {}): Record<string, string | undefined> => ({
      HOME: home,
      FX_HOME: fxHome,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/unexpected-gemini`,
      FX_E2E_DISABLE_DOTENV: "1",
      FX_MODEL: options.model ?? GLM_MODEL,
      AI_GATEWAY_API_KEY: "synthetic-key",
      VERCEL_OIDC_TOKEN: undefined,
      VERCEL_TOKEN: undefined,
      ...proxyEnv(proxy),
      ...extra,
    });

    const writeSettings = (next: Record<string, unknown>) => {
      writeFileSync(join(fxHome, "settings.json"), JSON.stringify(next), { mode: 0o600 });
    };

    return { home, workspace, imagePath, proxy, requests, envFor, writeSettings };
  }

  function findToolResultPart(body: string, callId: string): { type?: string; value?: unknown } | undefined {
    const parsed = JSON.parse(body) as { prompt?: Array<{ content?: unknown }> };
    const part = (parsed.prompt ?? [])
      .flatMap((msg) => (Array.isArray(msg.content) ? msg.content : []) as Array<Record<string, unknown>>)
      .find((entry) => entry.type === "tool-result" && entry.toolCallId === callId);
    return part?.output as { type?: string; value?: unknown } | undefined;
  }

  function expectDeadEnd(text: string) {
    expect(text).toMatch(/does not accept inline images|cannot see|cannot inspect/i);
    expect(text).toMatch(/no vision fallback|without.*vision|unavailable/i);
    expect(text).not.toMatch(/ask the user to attach.*directly/i);
    expect(text).not.toMatch(/through the vision tool/i);
    expect(text).not.toMatch(/call vision/i);
  }

  test("global permission.vision deny hides vision and emits dead-end on read_file PNG", async () => {
    for (const rule of ["deny", { "*": "deny" }] as const) {
      for (const mode of ["--auto", "--ask"] as const) {
        let mainStep = 0;
        const f = await createFixture({ permission: { vision: rule } }, () =>
          ++mainStep === 1
            ? fakeGatewayToolCall("r_deny", "read_file", { path: "logo.png" })
            : fakeGatewayFinalText("READ_DENY_OK"),
        );

        const res = await runFx(["ask", "--json", mode, "--no-color", "Read logo.png."], {
          cwd: f.workspace,
          env: f.envFor(),
          timeoutMs: TIMEOUT,
        });
        const label = `rule=${JSON.stringify(rule)} mode=${mode}`;
        expect(res.code, `${label}: ${res.stderr}`).toBe(0);
        expect(f.requests.filter((r) => r.model === GEMINI_MODEL), label).toHaveLength(0);
        expect(f.requests, label).toHaveLength(2);
        for (const req of f.requests) {
          expect(req.tools, label).not.toContain("vision");
          expect(req.toolChoice?.type, label).not.toBe("required");
        }
        expectDeadEnd(toolResultText(f.requests[1]!.body, "r_deny"));
        expect(f.proxy.tried, label).toEqual([]);
      }
    }
  }, TIMEOUT * 3);

  test("global permission.vision deny withholds earlier-turn image on resume with dead-end message", async () => {
    const f = await createFixture({}, () => fakeGatewayFinalText("TURN_OK"), { model: GEMINI_MODEL });
    const first = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Remember this image."], {
      cwd: f.workspace,
      env: f.envFor({ FX_MODEL: GEMINI_MODEL }),
      timeoutMs: TIMEOUT,
    });
    expect(first.code, first.stderr).toBe(0);
    const sessionId = JSON.parse(first.stdout).session_id as string;
    const before = f.requests.length;

    f.writeSettings({ permission: { vision: "deny" } });
    const resumed = await runFx(["ask", "--json", "--auto", "--no-color", "--resume", sessionId, "Continue in text."], {
      cwd: f.workspace,
      env: f.envFor({ FX_MODEL: GLM_MODEL }),
      timeoutMs: TIMEOUT,
    });
    expect(resumed.code, resumed.stderr).toBe(0);
    const after = f.requests.slice(before);
    expect(after).toHaveLength(1);
    expect(after[0]!.model).toBe(GLM_MODEL);
    expect(after[0]!.tools).not.toContain("vision");
    expect(after[0]!.toolChoice?.type).not.toBe("required");
    expect(after[0]!.body).not.toContain('"type":"file"');
    expectDeadEnd(after[0]!.body);
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT * 2);

  test("global permission.vision deny fails fast on --image with zero HTTP calls", async () => {
    for (const rule of ["deny", { "*": "deny" }] as const) {
      for (const mode of ["--auto", "--ask"] as const) {
        const f = await createFixture({ permission: { vision: rule } }, () => fakeGatewayFinalText("UNEXPECTED"));
        const label = `rule=${JSON.stringify(rule)} mode=${mode}`;

        const jsonRes = await runFx(["ask", "--json", mode, "--no-color", "--image", f.imagePath, "Describe it."], {
          cwd: f.workspace,
          env: f.envFor(),
          timeoutMs: TIMEOUT,
        });
        expect(jsonRes.code, label).toBe(1);
        expect(f.requests, `${label} json`).toHaveLength(0);
        expect(JSON.parse(jsonRes.stdout.trim()).error, label).toBe("SubscriptionNativeImageUnavailable");

        const textRes = await runFx(["ask", mode, "--no-color", "--image", f.imagePath, "Describe it."], {
          cwd: f.workspace,
          env: f.envFor(),
          timeoutMs: TIMEOUT,
        });
        expect(textRes.code, label).toBe(1);
        expect(f.requests, `${label} text`).toHaveLength(0);
        expect(textRes.stdout, label).toBe("");
        expect(textRes.stderr, label).toMatch(/image/i);
        expect(textRes.stderr, label).toMatch(/model/i);
        expect(textRes.stderr, label).toMatch(/vision|fallback|unavailable/i);
        expect(textRes.stderr, label).not.toContain("RequiredVisionToolCallMissing");
        expect(textRes.stderr, label).not.toContain("SubscriptionNativeImageUnavailable");
        expect(f.proxy.tried, label).toEqual([]);
      }
    }
  }, TIMEOUT * 3);

  test("control: --yolo ignores permission.vision deny and still runs vision fallback", async () => {
    let mainStep = 0;
    const f = await createFixture({ permission: { vision: "deny" } }, (req) => {
      if (req.model === GEMINI_MODEL) return fakeGatewayFinalText(VISION_RESULT);
      return ++mainStep === 1
        ? fakeGatewayToolCall("v_yolo", "vision", { image_ids: [1], focus: "describe" })
        : fakeGatewayFinalText("YOLO_OK");
    });

    const res = await runFx(["ask", "--json", "--yolo", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(f.requests[0]?.tools).toContain("vision");
    expect(f.requests.filter((r) => r.model === GEMINI_MODEL)).toHaveLength(1);
    expect(JSON.parse(res.stdout).final_output).toBe("YOLO_OK");
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT * 2);

  test("control: scoped and overridden permission.vision deny rules keep vision offered", async () => {
    for (const rule of [{ "*.png": "deny" }, { "*": "deny", "a.png": "allow" }] as const) {
      let mainStep = 0;
      const f = await createFixture({ permission: { vision: rule } }, () =>
        ++mainStep === 1
          ? fakeGatewayToolCall("r_scoped", "read_file", { path: "logo.png" })
          : fakeGatewayFinalText("SCOPED_OK"),
      );

      const res = await runFx(["ask", "--json", "--auto", "--no-color", "Read logo.png."], {
        cwd: f.workspace,
        env: f.envFor(),
        timeoutMs: TIMEOUT,
      });
      const label = JSON.stringify(rule);
      expect(res.code, `${label}: ${res.stderr}`).toBe(0);
      expect(f.requests, label).toHaveLength(2);
      expect(f.requests[0]?.tools, label).toContain("vision");
      expect(toolResultText(f.requests[1]!.body, "r_scoped"), label).toContain("through the vision tool");
      expect(f.proxy.tried, label).toEqual([]);
    }
  }, TIMEOUT * 2);

  test("subagent hides vision and emits dead-end when profile omits vision or parent denies it", async () => {
    const cases = [
      { label: "profile auto", mode: "--auto" as const, settings: {}, profile: "reader" as string | undefined },
      { label: "profile yolo", mode: "--yolo" as const, settings: {}, profile: "reader" as string | undefined },
      { label: "parent deny auto", mode: "--auto" as const, settings: { permission: { vision: "deny" } }, profile: undefined },
    ];
    for (const entry of cases) {
      const childRequests: GatewayReq[] = [];
      let childReadBody = "";
      let childVisionPart: { type?: string; value?: unknown } | undefined;
      const f = await createFixture(
        entry.settings,
        (req) => {
          if (req.model === GEMINI_MODEL) return fakeGatewayFinalText(VISION_RESULT);
          if (req.body.includes("You are the subagent")) {
            childRequests.push(req);
            if (req.body.includes('"toolCallId":"cv_direct"')) {
              childVisionPart = findToolResultPart(req.body, "cv_direct");
              return fakeGatewayFinalText("CHILD_FINISHED");
            }
            if (req.body.includes('"toolCallId":"cr_img"')) {
              childReadBody = toolResultText(req.body, "cr_img");
              return fakeGatewayToolCall("cv_direct", "vision", { paths: ["logo.png"], focus: "desc" });
            }
            return fakeGatewayToolCall("cr_img", "read_file", { path: "logo.png" });
          }
          if (req.body.includes("CHILD_FINISHED")) return fakeGatewayFinalText("PARENT_FINISHED");
          if (req.body.includes('"toolCallId":"sp_restricted"')) return fakeGatewayFinalText("PARENT_WAIT");
          return fakeGatewayToolCall("sp_restricted", "subagent", {
            request: {
              action: "message",
              agent: "worker",
              ...(entry.profile ? { profile: entry.profile } : {}),
              message: "Inspect logo.png",
            },
          });
        },
        entry.profile ? { profiles: { reader: { description: "Read only", tools: ["read_file"] } } } : {},
      );

      const res = await runFx(["ask", "--json", entry.mode, "--no-color", "Delegate image read."], {
        cwd: f.workspace,
        env: f.envFor(),
        timeoutMs: TIMEOUT * 2,
      });
      expect(res.code, `${entry.label}: ${res.stderr}`).toBe(0);
      expect(f.requests.filter((r) => r.model === GEMINI_MODEL), entry.label).toHaveLength(0);
      expect(childRequests.length, entry.label).toBeGreaterThanOrEqual(2);
      expect(childRequests[0]!.tools, entry.label).toContain("read_file");
      for (const req of childRequests) {
        expect(req.tools, entry.label).not.toContain("vision");
        expect(req.toolChoice?.type, entry.label).not.toBe("required");
      }
      expectDeadEnd(childReadBody);
      expect(childVisionPart?.type, entry.label).toBe("error-text");
      expect(f.proxy.tried, entry.label).toEqual([]);
    }
  }, TIMEOUT * 4);

  test(
    "outside fuzz (fixed seed 0x7512f00d): split UTF-8 SSE across shuffled deny/allow/scoped/overridden rules and modes",
    async () => {
      const SEED = 0x7512f00d;
      const SECRET_OPENAI = "sk-proj-VisionFuzzSecret9876543210abcdef";
      const SECRET_BEARER = "vision-fuzz-bearer-123456";
      const SECRET_GATEWAY = "vck_VisionFuzzKey0123456789abcdef";
      const MODELS_JSON = JSON.stringify({
        data: [
          { id: GLM_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 },
          { id: GEMINI_MODEL, type: "language", tags: ["vision", "file-input", "tool-use"], context_window: 128_000 },
        ],
      });

      function mulberry32(seed: number): () => number {
        let state = seed >>> 0;
        return () => {
          state = (state + 0x6d2b79f5) >>> 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return (t ^ (t >>> 14)) >>> 0;
        };
      }

      const finishEvents = (events: Array<Record<string, unknown>>): string => {
        const hasToolCall = events.some((event) => event.type === "tool-call");
        const all = [
          ...events,
          {
            type: "finish",
            finishReason: { unified: hasToolCall ? "tool-calls" : "stop", raw: hasToolCall ? "tool_calls" : "stop" },
            usage: { inputTokens: { total: 40 }, outputTokens: { total: 10 } },
          },
        ];
        return `${all.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`;
      };

      const toChunkedWire = (body: Buffer, chunkRng: () => number): Buffer => {
        const parts: Buffer[] = [];
        let offset = 0;
        while (offset < body.length) {
          const step = Math.min(body.length - offset, 1 + (chunkRng() % 13));
          parts.push(Buffer.from(`${step.toString(16)}\r\n`, "ascii"), body.subarray(offset, offset + step), Buffer.from("\r\n", "ascii"));
          offset += step;
        }
        parts.push(Buffer.from("0\r\n\r\n", "ascii"));
        return Buffer.concat(parts);
      };

      const decodeChunked = (buf: Buffer): { body: Buffer; complete: boolean } => {
        const chunks: Buffer[] = [];
        let offset = 0;
        while (true) {
          const lineEnd = buf.indexOf("\r\n", offset);
          if (lineEnd < 0) return { body: Buffer.alloc(0), complete: false };
          const sizeText = buf.subarray(offset, lineEnd).toString("ascii").split(";")[0]!.trim();
          const size = Number.parseInt(sizeText, 16);
          if (!Number.isFinite(size) || size < 0) return { body: Buffer.alloc(0), complete: false };
          offset = lineEnd + 2;
          if (size === 0) {
            if (buf.length < offset + 2) return { body: Buffer.alloc(0), complete: false };
            return { body: Buffer.concat(chunks), complete: true };
          }
          if (buf.length < offset + size + 2) return { body: Buffer.alloc(0), complete: false };
          chunks.push(buf.subarray(offset, offset + size));
          offset += size + 2;
        }
      };

      type RawAction =
        | { kind: "sse"; body: string; chunked: boolean }
        | { kind: "raw"; head: string; body: Buffer };

      let utf8ContinuationSplits = 0;
      let totalFragments = 0;
      let badFragmentSizes = 0;

      const startRawGateway = async (baseSeed: number, onChat: (req: GatewayReq) => RawAction) => {
        const sockets = new Set<Socket>();
        const immediates = new Set<ReturnType<typeof setImmediate>>();
        const requests: GatewayReq[] = [];
        const callbackErrors: string[] = [];
        let stopped = false;
        let connSeq = 0;

        const sendFragmented = (socket: Socket, data: Buffer, chunkRng: () => number) => {
          let offset = 0;
          const step = () => {
            if (stopped || socket.destroyed || !socket.writable) return;
            if (offset >= data.length) {
              socket.end();
              return;
            }
            let size = 1 + (chunkRng() % 13);
            if (offset + size > data.length) size = data.length - offset;
            if (offset + size < data.length) {
              for (let probe = offset + 1; probe < offset + size; probe += 1) {
                if ((data[probe]! & 0xc0) === 0x80) {
                  size = probe - offset;
                  break;
                }
              }
            }
            if (offset + size < data.length && (data[offset + size]! & 0xc0) === 0x80) {
              utf8ContinuationSplits += 1;
            }
            totalFragments += 1;
            if (size < 1 || size > 13) badFragmentSizes += 1;
            const slice = data.subarray(offset, offset + size);
            offset += size;
            try {
              socket.write(slice);
            } catch {
              return;
            }
            const handle = setImmediate(() => {
              immediates.delete(handle);
              step();
            });
            immediates.add(handle);
          };
          const handle = setImmediate(() => {
            immediates.delete(handle);
            step();
          });
          immediates.add(handle);
        };

        const dispatch = (socket: Socket, method: string, path: string, headers: Record<string, string>, body: string) => {
          try {
            if (stopped || socket.destroyed) return;
            const pathname = path.split("?")[0] ?? path;
            if (method === "GET" && pathname === "/coding-agent/v1/models") {
              const payload = Buffer.from(MODELS_JSON, "utf8");
              socket.end(
                `HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${payload.length}\r\nConnection: close\r\n\r\n${MODELS_JSON}`,
              );
              return;
            }
            if (method === "POST" && pathname === "/v4/ai/evaluation-model") {
              const evalJson = JSON.stringify({
                answers: { decision: { type: "choice", choice: "clear", probabilities: { clear: 0.99, caution: 0.01 } } },
                rounding: { probabilityDecimals: 2, scoreDecimals: 2 },
                usage: { inputTokens: 10, outputTokens: 2 },
                warnings: [],
                providerMetadata: { typesafe: { confidence: { decision: 0.97 } } },
              });
              const payload = Buffer.from(evalJson, "utf8");
              socket.end(
                `HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${payload.length}\r\nConnection: close\r\n\r\n${evalJson}`,
              );
              return;
            }
            if (method !== "POST") {
              socket.end("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
              return;
            }
            if (body.includes(TITLE_GENERATION_MARKER)) {
              const titleBody = Buffer.from(finishEvents([{ type: "text-delta", id: "t", delta: "fuzz title" }]), "utf8");
              const titleHead = Buffer.from(
                `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${titleBody.length}\r\nConnection: close\r\n\r\n`,
                "ascii",
              );
              socket.end(Buffer.concat([titleHead, titleBody]));
              return;
            }
            const parsed = JSON.parse(body) as {
              tools?: Array<{ name: string }>;
              toolChoice?: { type?: string };
            };
            const req: GatewayReq = {
              model: headers["ai-language-model-id"] ?? null,
              tools: (parsed.tools ?? []).map((tool) => tool.name),
              toolChoice: parsed.toolChoice,
              body,
            };
            requests.push(req);
            const action = onChat(req);
            const chunkRng = mulberry32(baseSeed ^ (++connSeq * 0x9e3779b1));
            if (action.kind === "raw") {
              sendFragmented(socket, Buffer.concat([Buffer.from(action.head, "ascii"), action.body]), chunkRng);
              return;
            }
            const bodyBuf = Buffer.from(action.body, "utf8");
            if (action.chunked) {
              const head = Buffer.from(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
                "ascii",
              );
              sendFragmented(socket, Buffer.concat([head, toChunkedWire(bodyBuf, chunkRng)]), chunkRng);
              return;
            }
            const head = Buffer.from(
              `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${bodyBuf.length}\r\nConnection: close\r\n\r\n`,
              "ascii",
            );
            sendFragmented(socket, Buffer.concat([head, bodyBuf]), chunkRng);
          } catch (err) {
            callbackErrors.push(String(err));
            try {
              socket.destroy();
            } catch {}
          }
        };

        const server = createServer((socket) => {
          sockets.add(socket);
          socket.on("close", () => sockets.delete(socket));
          socket.on("error", () => {});
          let buf: Buffer<ArrayBufferLike> = Buffer.alloc(0);
          let handled = false;
          socket.on("data", (chunk) => {
            if (handled || stopped) return;
            try {
              buf = Buffer.concat([buf, chunk]);
              const headEnd = buf.indexOf("\r\n\r\n");
              if (headEnd < 0) return;
              const lines = buf.subarray(0, headEnd).toString("latin1").split("\r\n");
              const [method = "", path = ""] = (lines[0] ?? "").split(" ");
              const headers: Record<string, string> = {};
              for (const line of lines.slice(1)) {
                const colon = line.indexOf(":");
                if (colon < 0) continue;
                headers[line.slice(0, colon).trim().toLowerCase()] = line.slice(colon + 1).trim();
              }
              const rest = buf.subarray(headEnd + 4);
              const te = headers["transfer-encoding"]?.toLowerCase() ?? "";
              if (te.includes("chunked")) {
                const decoded = decodeChunked(rest);
                if (!decoded.complete) return;
                handled = true;
                dispatch(socket, method, path, headers, decoded.body.toString("utf8"));
                return;
              }
              const contentLength = Number.parseInt(headers["content-length"] ?? "0", 10);
              if (!Number.isFinite(contentLength) || contentLength < 0 || rest.length < contentLength) return;
              handled = true;
              dispatch(socket, method, path, headers, rest.subarray(0, contentLength).toString("utf8"));
            } catch (err) {
              callbackErrors.push(String(err));
              try {
                socket.destroy();
              } catch {}
            }
          });
        });

        await new Promise<void>((resolve, reject) => {
          server.once("error", reject);
          server.listen(0, "127.0.0.1", () => resolve());
        });
        const port = (server.address() as AddressInfo).port;
        const stop = async () => {
          if (stopped) return;
          stopped = true;
          for (const handle of Array.from(immediates)) clearImmediate(handle);
          immediates.clear();
          for (const socket of Array.from(sockets)) socket.destroy();
          sockets.clear();
          await new Promise<void>((resolve) => server.close(() => resolve()));
        };
        return {
          baseUrl: `http://127.0.0.1:${port}`,
          chatUrl: `http://127.0.0.1:${port}/v4/ai/language-model`,
          requests,
          callbackErrors,
          stop,
        };
      };

      const assertNoSecretsOrAnsi = (label: string, home: string, stdout: string, stderr: string) => {
        const secrets = [SECRET_OPENAI, "VisionFuzzSecret9876543210abcdef", SECRET_BEARER, SECRET_GATEWAY];
        const checkText = (where: string, text: string) => {
          for (const secret of secrets) {
            expect(text, `${label} ${where} leaked secret`).not.toContain(secret);
          }
          expect(text, `${label} ${where} leaked raw ESC`).not.toContain("\x1b");
          expect(text, `${label} ${where} leaked JSON-escaped ESC`).not.toMatch(/\\u001b/i);
        };
        checkText("stdout", stdout);
        checkText("stderr", stderr);
        if (existsSync(storeRoot(home))) {
          for (const sid of savedSessionIds(home)) {
            const dir = sessionDir(home, sid);
            for (const entry of readdirSync(dir)) {
              if (entry.endsWith(".json") || entry.endsWith(".jsonl")) {
                checkText(`session:${sid}/${entry}`, readFileSync(join(dir, entry), "utf8"));
              }
            }
          }
        }
      };

      type TrialSpec = {
        ruleKind: "deny_str" | "deny_glob" | "none" | "scoped" | "overridden";
        cliMode: "--ask" | "--auto" | "--yolo";
        via: "read_file" | "image";
        chunked: boolean;
        invokeVision?: "ok" | "http_400_tainted";
      };

      const trials: TrialSpec[] = [
        { ruleKind: "deny_str", cliMode: "--ask", via: "read_file", chunked: true },
        { ruleKind: "deny_glob", cliMode: "--auto", via: "read_file", chunked: false },
        { ruleKind: "deny_str", cliMode: "--auto", via: "image", chunked: true },
        { ruleKind: "deny_glob", cliMode: "--ask", via: "image", chunked: false },
        { ruleKind: "deny_str", cliMode: "--yolo", via: "image", chunked: true, invokeVision: "ok" },
        { ruleKind: "none", cliMode: "--auto", via: "read_file", chunked: false },
        { ruleKind: "none", cliMode: "--auto", via: "image", chunked: true, invokeVision: "http_400_tainted" },
        { ruleKind: "scoped", cliMode: "--auto", via: "read_file", chunked: true },
        { ruleKind: "overridden", cliMode: "--ask", via: "read_file", chunked: false },
        { ruleKind: "scoped", cliMode: "--yolo", via: "read_file", chunked: true },
      ];

      const rng = mulberry32(SEED);
      for (let i = trials.length - 1; i > 0; i -= 1) {
        const j = rng() % (i + 1);
        const tmp = trials[i]!;
        trials[i] = trials[j]!;
        trials[j] = tmp;
      }

      const ruleSetting = (kind: TrialSpec["ruleKind"]): Record<string, unknown> => {
        switch (kind) {
          case "deny_str":
            return { permission: { vision: "deny" } };
          case "deny_glob":
            return { permission: { vision: { "*": "deny" } } };
          case "none":
            return {};
          case "scoped":
            return { permission: { vision: { "*.png": "deny" } } };
          case "overridden":
            return { permission: { vision: { "*": "deny", "a.png": "allow" } } };
        }
      };

      for (let trial = 0; trial < trials.length; trial += 1) {
        const spec = trials[trial]!;
        const label = `seed=0x${SEED.toString(16)} trial=${trial} ${spec.ruleKind} ${spec.cliMode} ${spec.via}`;
        const sentinel = `FUZZ_SENTINEL_${trial}_cafe_日本語_é`;
        const home = realpathSync(createIsolatedTestHome());
        const fxHome = join(home, ".fx");
        const workspace = join(home, "workspace");
        const imagePath = join(workspace, "tiny.png");
        mkdirSync(fxHome, { recursive: true, mode: 0o700 });
        mkdirSync(workspace, { recursive: true });
        copyFileSync(IMAGE_PATH, imagePath);
        writeFileSync(join(fxHome, "settings.json"), JSON.stringify(ruleSetting(spec.ruleKind)), { mode: 0o600 });

        let proxy: WatchProxy | undefined;
        let gateway: Awaited<ReturnType<typeof startRawGateway>> | undefined;
        try {
          proxy = await WatchProxy.start();
          let mainStep = 0;
          let visionCallsSent = 0;
          const expectHidden = (spec.ruleKind === "deny_str" || spec.ruleKind === "deny_glob") && spec.cliMode !== "--yolo";

          gateway = await startRawGateway(SEED + trial * 97, (req) => {
            if (req.model === GEMINI_MODEL) {
              visionCallsSent += 1;
              if (spec.invokeVision === "http_400_tainted") {
                const tainted = Buffer.from(
                  `\x1b[31mvision boom ${SECRET_OPENAI} Bearer ${SECRET_BEARER} ${SECRET_GATEWAY}\x1b[0m`,
                  "utf8",
                );
                return {
                  kind: "raw",
                  head: `HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: ${tainted.length}\r\nConnection: close\r\n\r\n`,
                  body: tainted,
                };
              }
              return {
                kind: "sse",
                body: finishEvents([{ type: "text-delta", id: "v", delta: visionResult(1, sentinel) }]),
                chunked: spec.chunked,
              };
            }
            mainStep += 1;
            if (spec.via === "read_file" && mainStep === 1) {
              return {
                kind: "sse",
                body: finishEvents([{ type: "tool-call", toolCallId: `rf_${trial}`, toolName: "read_file", input: { path: "tiny.png" } }]),
                chunked: spec.chunked,
              };
            }
            if (spec.via === "image" && spec.invokeVision && mainStep === 1) {
              return {
                kind: "sse",
                body: finishEvents([{ type: "tool-call", toolCallId: `vf_${trial}`, toolName: "vision", input: { image_ids: [1], focus: "describe" } }]),
                chunked: spec.chunked,
              };
            }
            return {
              kind: "sse",
              body: finishEvents([{ type: "text-delta", id: "a", delta: sentinel }]),
              chunked: spec.chunked,
            };
          });

          const env: Record<string, string | undefined> = {
            HOME: home,
            FX_HOME: fxHome,
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/unexpected-gemini`,
            FX_E2E_DISABLE_DOTENV: "1",
            FX_MODEL: GLM_MODEL,
            AI_GATEWAY_API_KEY: SECRET_GATEWAY,
            VERCEL_OIDC_TOKEN: undefined,
            VERCEL_TOKEN: undefined,
            ...proxyEnv(proxy),
          };
          const args = [
            "ask",
            "--json",
            spec.cliMode,
            "--no-color",
            ...(spec.via === "image" ? ["--image", imagePath] : []),
            spec.via === "image" ? "Describe tiny.png." : "Read tiny.png.",
          ];
          const res = await runFx(args, { cwd: workspace, env, timeoutMs: TIMEOUT * 2 });
          expect(gateway.callbackErrors, label).toEqual([]);
          if (expectHidden) {
            expect(visionCallsSent, label).toBe(0);
            for (const req of gateway.requests) {
              expect(req.tools, label).not.toContain("vision");
              expect(req.toolChoice?.type, label).not.toBe("required");
            }
            if (spec.via === "image") {
              expect(res.code, `${label}: ${res.stderr}`).toBe(1);
              expect(gateway.requests, label).toHaveLength(0);
              expect(JSON.parse(res.stdout.trim()).error, label).toBe("SubscriptionNativeImageUnavailable");
            } else {
              expect(res.code, `${label}: ${res.stderr}`).toBe(0);
              expect(gateway.requests, label).toHaveLength(2);
              expectDeadEnd(toolResultText(gateway.requests[1]!.body, `rf_${trial}`));
              expect(JSON.parse(res.stdout).final_output, label).toBe(sentinel);
            }
          } else {
            expect(res.code, `${label}: ${res.stderr}`).toBe(0);
            expect(gateway.requests[0]?.tools, label).toContain("vision");
            if (spec.invokeVision) {
              expect(visionCallsSent, label).toBe(1);
            } else {
              expect(toolResultText(gateway.requests[1]!.body, `rf_${trial}`), label).toContain("through the vision tool");
            }
            expect(JSON.parse(res.stdout).final_output, label).toBe(sentinel);
          }
          assertNoSecretsOrAnsi(label, home, res.stdout, res.stderr);
          expect(proxy.tried, label).toEqual([]);
        } finally {
          await gateway?.stop();
          proxy?.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      expect(totalFragments).toBeGreaterThan(0);
      expect(badFragmentSizes).toBe(0);
      expect(utf8ContinuationSplits).toBeGreaterThan(0);
    },
    TIMEOUT * 6,
  );
});
