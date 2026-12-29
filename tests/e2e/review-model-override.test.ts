import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fxChildEnv, runFx } from "../evals/eval-helpers";
import { parseTrace } from "./deferred-shell-helpers";
import { bunSpawnFx } from "./fx-spawn";
import {
  fakeGatewayFinalText,
  fakeShellRun,
  startFakeGateway,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
/** The SIGINT test's timeout: well under the Jev review's 30-second deadline. */
const SIGINT_TEST_TIMEOUT = 10_000;
const MODEL = "openai/gpt-5";
const EXECUTED_MARKER = "JEV_OVERRIDE_EXECUTED";

/** `fx ask --json` stdout without each tool call's `arguments`, which name the
 * marker whether or not the command ran, so the marker shows only from its run. */
function withoutToolArguments(stdout: string): string {
  const json = JSON.parse(stdout);
  for (const call of json.tool_calls ?? []) delete call.arguments;
  return JSON.stringify(json);
}
const JEV_MODEL_ID = "typesafeai/jev";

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

// A System One endpoint that reads the review request and never answers.
// `requested` resolves once the first request arrives.
function startStalledJevStub() {
  let markRequested: () => void = () => {};
  const requested = new Promise<void>((resolve) => {
    markRequested = resolve;
  });
  const server = Bun.listen({
    hostname: "127.0.0.1",
    port: 0,
    socket: {
      data() {
        markRequested();
      },
    },
  });
  const stub = {
    requested,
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
    FX_MODEL: MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
    ...extra,
  };
}

describe("review model override", () => {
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
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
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
      expect(withoutToolArguments(result.stdout)).not.toContain(EXECUTED_MARKER);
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
      expect(withoutToolArguments(result.stdout)).not.toContain(EXECUTED_MARKER);
      // A cut-off answer is sent again until the retry budget ends.
      expect(jev.requests()).toBeGreaterThan(1);
    },
    TIMEOUT,
  );

  test(
    "a SIGINT ends fx ask while its Jev review waits on a server that never answers",
    async () => {
      const root = createIsolatedRoot();
      const jev = startStalledJevStub();
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeGatewayFinalText("Ran the command."),
      ]);
      gateways.push(gateway);
      const ask = bunSpawnFx(["ask", "--auto", "--quiet", "--json", "Print the marker."], {
        cwd: root.workspace,
        env: fxChildEnv(
          overrideEnv(root, gateway, {
            FX_REVIEW_MODEL: JEV_MODEL_ID,
            TYPESAFE_API_KEY: "e2e-typesafe-key",
            TYPESAFE_BASE_URL: jev.url,
          }),
        ),
        stdout: "pipe",
        stderr: "pipe",
      });
      try {
        await jev.requested;
        ask.kill("SIGINT");
        // The review's own deadline is 30 seconds, so an exit within this
        // test's timeout comes from the cancel.
        await ask.exited;
        expect(await new Response(ask.stdout).text()).not.toContain(EXECUTED_MARKER);
      } finally {
        ask.kill("SIGKILL");
      }
    },
    SIGINT_TEST_TIMEOUT,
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
      expect(withoutToolArguments(result.stdout)).not.toContain(EXECUTED_MARKER);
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
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
      expect(jev.requests).toHaveLength(1);
      expect(gateway.classifierRequests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "review_model set to another gateway chat model keeps the gateway path with that model id",
    async () => {
      const root = createIsolatedRoot({ review_model: "openai/test-review-model" });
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
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("openai/test-review-model");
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
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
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
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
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
      expect(withoutToolArguments(result.stdout)).not.toContain(EXECUTED_MARKER);
      // A 500 is sent again until the retry budget ends.
      expect(gateway.evaluationRequests.length).toBeGreaterThan(1);
      expect(gateway.classifierRequests).toHaveLength(0);
    },
    TIMEOUT,
  );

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
      expect(withoutToolArguments(result.stdout)).not.toContain(EXECUTED_MARKER);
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
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
      expect(jev.requests).toHaveLength(1);
      expect(gateway.evaluationRequests).toHaveLength(0);
      expect(gateway.classifierRequests).toHaveLength(0);
    },
    TIMEOUT,
  );
  test("[dev-experiment:ai_reporting] gateway eval attaches reporting headers and direct omits", async () => {
    const root = createIsolatedRoot(), jev = startJevStub("clear");
    for (const direct of [false, true]) {
      const log = join(root.root, `rpt-${direct}.log`), gw = startFakeGateway([fakeShellRun("c1", "true"), fakeGatewayFinalText("ok")]); gateways.push(gw);
      const r = await runFx(["ask", "--auto", "--quiet", "--json", "--no-save", "go"], { cwd: root.workspace, timeoutMs: TIMEOUT, env: overrideEnv(root, gw, { FX_REVIEW_MODEL: JEV_MODEL_ID, FX_TRACE_LOG: log, FX_TRACE_SCOPES: "ai_reporting", FX_AI_REPORTING_TAGS: "team:eval", FX_AI_REPORTING_USER: "u-eval", ...(direct ? { TYPESAFE_API_KEY: "k", TYPESAFE_BASE_URL: jev.url } : { TYPESAFE_API_KEY: undefined, TYPESAFE_BASE_URL: undefined }) }) });
      const h = (direct ? jev.requests : gw.evaluationRequests)[0]!.headers; expect(r.code, r.stderr).toBe(0); expect(direct ? gw.evaluationRequests.length : jev.requests.length).toBe(0); expect(h.get("ai-reporting-tags")).toBe(direct ? null : "team:eval"); expect(h.get("ai-reporting-user")).toBe(direct ? null : "u-eval");
      expect(existsSync(log)).toBe(true); const raw = readFileSync(log, "utf8"), hrs = parseTrace(log).filter((e) => e.scope === "ai_reporting" && e.event === "headers_resolved" && e.fields.route === "gateway_eval"); expect(raw).not.toContain("team:eval"); expect(raw).not.toContain("u-eval"); expect(hrs).toHaveLength(direct ? 0 : 1);
      if (!direct) expect(hrs.every((e) => e.fields.v === "1" && e.fields.attached === "2" && e.fields.tags === "1" && e.fields.user === "6")).toBe(true);
    }
  }, TIMEOUT);
});
