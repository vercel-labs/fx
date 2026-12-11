import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, mkdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import {
  fakeGatewayFinalText,
  fakeShellRun,
  startFakeGateway,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const MODEL = "openai/gpt-5";
const EXECUTED_MARKER = "JEV_OVERRIDE_EXECUTED";
const JEV_MODEL_ID = "typesafeai/jev";
const EVALUATION_MODEL = "fixture/reviewer";

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
};

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
const jevServers: Array<{ stop(): void }> = [];

afterEach(() => {
  for (const server of jevServers.splice(0)) server.stop();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createIsolatedRoot(settings: Record<string, unknown> = {}): IsolatedRoot {
  const root = realpathSync(
    mkdtempSync(join(tmpdir(), "fx-review-model-override-e2e-")),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission: {}, ...settings }),
  );
  roots.push(root);
  return { root, home, workspace: realpathSync(workspace) };
}

function jevResponse(decision: "clear" | "caution") {
  return {
    model: "jev-1.13.0",
    answers: {
      decision: {
        type: "choice",
        choice: decision,
        probabilities:
          decision === "clear"
            ? { clear: 0.99, caution: 0.01 }
            : { clear: 0.02, caution: 0.98 },
        confidence: 0.97,
      },
    },
    usage: { input_tokens: 100, output_tokens: 10 },
  };
}

function startJevStub(decision: "clear" | "caution" = "clear") {
  const requests: Array<{ body: string; headers: Headers }> = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      if (req.method !== "POST") return new Response("not found", { status: 404 });
      requests.push({ body: await req.text(), headers: new Headers(req.headers) });
      return Response.json(jevResponse(decision));
    },
  });
  const stub = {
    requests,
    url: `http://127.0.0.1:${server.port}/v1/systemone`,
    stop() {
      server.stop(true);
    },
  };
  jevServers.push(stub);
  return stub;
}

// A System One endpoint that answers 200 and drops the connection partway
// through the body.
function startCutJevStub() {
  let requests = 0;
  const body = JSON.stringify(jevResponse("clear"));
  const server = Bun.listen({
    hostname: "127.0.0.1",
    port: 0,
    socket: {
      data(socket) {
        requests++;
        socket.write(`HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: ${body.length}\r\n\r\n${body.slice(0, 20)}`);
        setTimeout(() => socket.terminate(), 50);
      },
    },
  });
  const stub = {
    requests: () => requests,
    url: `http://127.0.0.1:${server.port}/v1/systemone`,
    stop() {
      server.stop(true);
    },
  };
  jevServers.push(stub);
  return stub;
}

function overrideEnv(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  extra: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-review-model-override-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_SOUND: "0",
    FX_MODEL: MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
    ...extra,
  };
}

describe("review model override", () => {
  test(
    "an evaluation model uses the evaluation endpoint before executing the action",
    async () => {
      const root = createIsolatedRoot({ review_model: EVALUATION_MODEL });
      const jev = startJevStub();
      const marker = "decision-reviewed.txt";
      let markerExistedAtReview: boolean | undefined;
      const gateway = startFakeGateway([
        fakeShellRun("reviewed_action", `touch ${marker}`),
        fakeGatewayFinalText("Finished."),
      ], {
        publicModels: [{ id: EVALUATION_MODEL, type: "evaluation" }],
        evaluationResponse: () => {
          markerExistedAtReview = existsSync(join(root.workspace, marker));
          return Response.json({ answers: { decision: { type: "choice", choice: "clear" } } });
        },
      });
      gateways.push(gateway);
      const result = await runFx(["ask", "--auto", "--quiet", "--json", "Create the marker file."], {
        cwd: root.workspace,
        env: overrideEnv(root, gateway, { FX_REVIEW_MODEL: undefined, TYPESAFE_API_KEY: "e2e-typesafe-key", TYPESAFE_BASE_URL: jev.url }),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, result.stderr).toBe(0);
      expect(markerExistedAtReview).toBe(false);
      expect(jev.requests).toHaveLength(0);
      expect(gateway.publicModelRequests.map(r => new URL(r.url).pathname)).toEqual([`/v1/models/${EVALUATION_MODEL}`]);
      for (const lookup of gateway.publicModelRequests) expect(lookup.headers.has("authorization")).toBe(false);
      expect(gateway.evaluationRequests).toHaveLength(1);
      expect(gateway.classifierRequests).toHaveLength(0);
      const request = gateway.evaluationRequests[0];
      expect(request.headers.get("ai-language-model-id")).toBe(EVALUATION_MODEL);
      expect(request.headers.get("authorization")).toBe("Bearer fake-review-model-override-key");
      expect(JSON.parse(request.body)).toMatchObject({
        model: EVALUATION_MODEL,
        state: { pending_action_tool: "shell", pending_action_call_id: "reviewed_action" },
        questions: { decision: { type: "choice" } },
      });
      expect(existsSync(join(root.workspace, marker))).toBe(true);
    },
    TIMEOUT,
  );

  for (const [label, response] of [
    ["unknown", () => new Response(null, { status: 404 })],
    ["unsupported", (id: string) => Response.json({ id, type: "image" })],
    ["mismatched", () => Response.json({ id: "another/model", type: "evaluation" })],
    ["unavailable", () => new Response(null, { status: 503 })],
  ] as const) test(`holds without calling a reviewer when catalog metadata is ${label}`, async () => {
    const reviewer = "test/looks-like-decisions";
    const root = createIsolatedRoot({ review_model: reviewer });
    const jev = startJevStub();
    const marker = "wrong-model-ran.txt";
    const gateway = startFakeGateway([
      fakeShellRun("mismatched_action", `touch ${marker}`),
      fakeGatewayFinalText("Finished."),
    ], { publicModelResponse: response });
    gateways.push(gateway);
    const result = await runFx(["ask", "--auto", "--quiet", "--json", "Create the marker file."], {
      cwd: root.workspace,
      env: overrideEnv(root, gateway, { FX_REVIEW_MODEL: undefined, TYPESAFE_API_KEY: "e2e-typesafe-key", TYPESAFE_BASE_URL: jev.url }),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("Finished.");
    expect(gateway.publicModelRequests.map(r => new URL(r.url).pathname)).toEqual([`/v1/models/${reviewer}`]);
    expect(jev.requests).toHaveLength(0);
    expect(gateway.evaluationRequests).toHaveLength(0);
    expect(gateway.classifierRequests).toHaveLength(0);
    expect(existsSync(join(root.workspace, marker))).toBe(false);
  }, TIMEOUT);

  test("an evaluation transport error never falls back to chat or TypeSafe", async () => {
    const root = createIsolatedRoot();
    const jev = startJevStub();
    const marker = join(root.workspace, "unreviewed.txt");
    const gateway = startFakeGateway([
      fakeShellRun("held_action", "touch unreviewed.txt"),
      fakeGatewayFinalText("Held."),
    ], {
      publicModels: [{ id: EVALUATION_MODEL, type: "evaluation" }],
      evaluationResponse: () => new Response(null, { status: 503 }),
    });
    gateways.push(gateway);
    const result = await runFx(["ask", "--auto", "--quiet", "--json", "Create the marker file."], {
      cwd: root.workspace,
      env: overrideEnv(root, gateway, {
        FX_REVIEW_MODEL: EVALUATION_MODEL,
        TYPESAFE_API_KEY: "e2e-typesafe-key",
        TYPESAFE_BASE_URL: jev.url,
        FX_TEST_REVIEW_RETRY_BUDGET_MS: "1500",
      }),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(gateway.publicModelRequests).toHaveLength(1);
    expect(gateway.evaluationRequests.length).toBeGreaterThan(1);
    expect(gateway.classifierRequests).toHaveLength(0);
    expect(jev.requests).toHaveLength(0);
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT);

  test(
    "FX_REVIEW_MODEL=typesafeai/jev routes the review to the System One endpoint and executes a cleared action",
    async () => {
      const root = createIsolatedRoot();
      const jev = startJevStub("clear");
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(jev.requests).toHaveLength(1);
      expect(gateway.classifierRequests).toHaveLength(0);
      const review = JSON.parse(jev.requests[0].body);
      expect(review.model).toBe("jev-latest");
      expect(typeof review.state.review_policy).toBe("string");
      expect(review.state.review_policy.length).toBeGreaterThan(100);
      expect(review.state.pending_action_tool).toBe("shell");
      expect(review.state.pending_action_arguments).toContain(EXECUTED_MARKER);
      expect(review.questions.decision.type).toBe("choice");
      expect(Object.keys(review.questions.decision.criteria)).toEqual([
        "clear",
        "caution",
      ]);
      expect(jev.requests[0].headers.get("authorization")).toBe(
        "Bearer e2e-typesafe-key",
      );
    },
    TIMEOUT,
  );

  test(
    "a Jev caution holds the action and the loop continues",
    async () => {
      const root = createIsolatedRoot();
      const jev = startJevStub("caution");
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Understood, leaving it unexecuted."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      expect(result.stdout).toContain("Understood, leaving it unexecuted.");
      expect(jev.requests).toHaveLength(1);
    },
    TIMEOUT,
  );

  test(
    "a Jev answer cut off mid-body holds the action without crashing fx",
    async () => {
      const root = createIsolatedRoot();
      const jev = startCutJevStub();
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Understood, leaving it unexecuted."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "1500",
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.stderr).not.toContain("panic");
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      // A cut-off answer is sent again until the retry budget ends.
      expect(jev.requests()).toBeGreaterThan(1);
    },
    TIMEOUT,
  );

  test(
    "a proxy that rejects its credentials (407) ends the Jev review at once, without a retry",
    async () => {
      const root = createIsolatedRoot();
      // An HTTPS_PROXY that answers every CONNECT with 407.
      const connects: string[] = [];
      const proxy = Bun.listen({
        hostname: "127.0.0.1",
        port: 0,
        socket: {
          data(socket, data) {
            connects.push(Buffer.from(data).toString("latin1").split("\r\n")[0]);
            socket.end("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"fx\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
          },
        },
      });
      jevServers.push({ stop: () => proxy.stop(true) });
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Understood, leaving it unexecuted."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            // Not loopback, so the review goes through the proxy; the fake
            // gateway is loopback and stays direct.
            TYPESAFE_BASE_URL: "https://jev.invalid/v1/systemone",
            HTTPS_PROXY: `http://127.0.0.1:${proxy.port}`,
            https_proxy: undefined,
            ALL_PROXY: undefined,
            all_proxy: undefined,
            NO_PROXY: undefined,
            no_proxy: undefined,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      expect(connects).toEqual(["CONNECT jev.invalid:443 HTTP/1.1"]);
    },
    TIMEOUT,
  );

  test(
    "review_model in settings.json selects the Jev reviewer without the env var",
    async () => {
      const root = createIsolatedRoot({ review_model: JEV_MODEL_ID });
      const jev = startJevStub("clear");
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: undefined,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(jev.requests).toHaveLength(1);
      expect(gateway.classifierRequests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "review_model set to another gateway chat model keeps the gateway path with that model id",
    async () => {
      const reviewer = "openai/test-review-model";
      const root = createIsolatedRoot({ review_model: reviewer });
      const jev = startJevStub("clear");
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ], { publicModels: [{ id: reviewer, type: "language" }] });
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: undefined,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe(reviewer);
      expect(gateway.publicModelRequests.map(({ url }) => new URL(url).pathname)).toEqual([`/v1/models/${reviewer}`]);
      expect(gateway.evaluationRequests).toHaveLength(0);
      expect(jev.requests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "without FX_REVIEW_MODEL the default gateway reviewer is used even when TypeSafe credentials exist",
    async () => {
      const root = createIsolatedRoot();
      const jev = startJevStub("clear");
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: undefined,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("openai/gpt-5.6-luna");
      expect(jev.requests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "without TYPESAFE_API_KEY the Jev review goes through the gateway evaluation endpoint",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: undefined,
            TYPESAFE_BASE_URL: undefined,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(gateway.evaluationRequests).toHaveLength(1);
      expect(gateway.classifierRequests).toHaveLength(0);
      const review = JSON.parse(gateway.evaluationRequests[0].body);
      expect(review.model).toBe("typesafe-ai/jev");
      expect(review.questions.decision.type).toBe("choice");
      expect(
        gateway.evaluationRequests[0].headers.get("authorization"),
      ).toBe("Bearer fake-review-model-override-key");
      expect(
        gateway.evaluationRequests[0].headers.get("ai-language-model-id"),
      ).toBe("typesafe-ai/jev");
    },
    TIMEOUT,
  );

  test(
    "a failing Jev evaluation endpoint holds the action instead of executing unreviewed",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway(
        [
          fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
          fakeGatewayFinalText("Review unavailable, holding."),
        ],
        {
          evaluationResponse: new Response("upstream unavailable", {
            status: 500,
          }),
        },
      );
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: undefined,
            TYPESAFE_BASE_URL: undefined,
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "1500",
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      // A 500 is sent again until the retry budget ends.
      expect(gateway.evaluationRequests.length).toBeGreaterThan(1);
      expect(gateway.classifierRequests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test("provider_strict holds a catalog-selected Gateway evaluation without sending the action", async () => {
    const root = createIsolatedRoot({
      review_model: EVALUATION_MODEL,
      provider_order: ["azure"],
      provider_strict: true,
    });
    const marker = "strict-evaluation.txt";
    const jev = startJevStub();
    const gateway = startFakeGateway([
      fakeShellRun("held_action", `touch ${marker}`),
      fakeGatewayFinalText("Held."),
    ], { publicModels: [{ id: EVALUATION_MODEL, type: "evaluation" }] });
    gateways.push(gateway);
    const result = await runFx(["ask", "--auto", "--quiet", "--json", "Create the marker file."], {
      cwd: root.workspace,
      env: overrideEnv(root, gateway, {
        FX_REVIEW_MODEL: undefined,
        TYPESAFE_API_KEY: "e2e-typesafe-key",
        TYPESAFE_BASE_URL: jev.url,
      }),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(gateway.publicModelRequests.map(({ url }) => new URL(url).pathname)).toEqual([`/v1/models/${EVALUATION_MODEL}`]);
    expect(gateway.evaluationRequests).toHaveLength(0);
    expect(gateway.classifierRequests).toHaveLength(0);
    expect(jev.requests).toHaveLength(0);
    expect(gateway.requests).toHaveLength(2);
    expect(gateway.requests[1].body).toContain('\\"review_cause\\":\\"routing_restricted\\"');
    expect(existsSync(join(root.workspace, marker))).toBe(false);
  }, TIMEOUT);

  // AI Gateway's evaluation endpoint takes no provider list, so under
  // provider_strict the Jev review cannot stay with the listed providers.
  test(
    "under provider_strict the Jev review through AI Gateway is unavailable, and fx ask holds the action",
    async () => {
      const root = createIsolatedRoot({ provider_order: ["azure"], provider_strict: true });
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Review unavailable, holding."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: undefined,
            TYPESAFE_BASE_URL: undefined,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).not.toContain(EXECUTED_MARKER);
      expect(gateway.evaluationRequests).toHaveLength(0);
      expect(gateway.classifierRequests).toHaveLength(0);
      expect(gateway.requests).toHaveLength(2);
      // fx ask holds the action and names why the review gave no decision.
      expect(gateway.requests[1].body).toContain('\\"review_cause\\":\\"routing_restricted\\"');
    },
    TIMEOUT,
  );

  // A direct TypeSafe key is the person's own choice of service, outside the
  // AI Gateway setting.
  test(
    "under provider_strict a direct TypeSafe key still reviews and runs a cleared action",
    async () => {
      const root = createIsolatedRoot({ provider_order: ["azure"], provider_strict: true });
      const jev = startJevStub("clear");
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--auto", "--quiet", "--json", "Print the marker."],
        {
          cwd: root.workspace,
          env: overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(EXECUTED_MARKER);
      expect(jev.requests).toHaveLength(1);
      expect(gateway.evaluationRequests).toHaveLength(0);
      expect(gateway.classifierRequests).toHaveLength(0);
    },
    TIMEOUT,
  );
});
