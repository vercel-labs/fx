import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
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
const EXECUTED_MARKER = "REVIEW_OVERRIDE_EXECUTED";

/** `fx ask --json` stdout without each tool call's `arguments`, which name the
 * marker whether or not the command ran, so the marker shows only from its run. */
function withoutToolArguments(stdout: string): string {
  const json = JSON.parse(stdout);
  for (const call of json.tool_calls ?? []) delete call.arguments;
  return JSON.stringify(json);
}

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
  tracePath: string;
};

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
const stubServers: Array<{ stop(): void }> = [];

afterEach(() => {
  for (const server of stubServers.splice(0)) server.stop();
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
  const tracePath = join(root, "trace.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission: {}, ...settings }),
  );
  roots.push(root);
  return { root, home, workspace: realpathSync(workspace), tracePath };
}

function startRecordingStub() {
  const requests: Array<{ body: string; headers: Headers }> = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      requests.push({ body: await req.text(), headers: new Headers(req.headers) });
      return new Response("unexpected request", { status: 500 });
    },
  });
  const stub = {
    requests,
    url: `http://127.0.0.1:${server.port}/v1/systemone`,
    stop() {
      server.stop(true);
    },
  };
  stubServers.push(stub);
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
    FX_SOUND: "0",
    FX_TRACE_LOG: root.tracePath,
    FX_TRACE_SCOPES: "permission",
    NO_COLOR: "1",
    ...extra,
  };
}

describe("review model override", () => {
  test(
    "review_model set to another gateway chat model keeps the gateway path with that model id",
    async () => {
      const root = createIsolatedRoot({ review_model: "openai/test-review-model" });
      const stub = startRecordingStub();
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
            TYPESAFE_API_KEY: "e2e-ignored-key",
            TYPESAFE_BASE_URL: stub.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `trace: ${root.tracePath}\n${result.stderr}`).toBe(0);
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("openai/test-review-model");
      expect(stub.requests).toHaveLength(0);
      expect(gateway.evaluationRequests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "without FX_REVIEW_MODEL the default gateway reviewer is used even when legacy TypeSafe env vars exist",
    async () => {
      const root = createIsolatedRoot();
      const stub = startRecordingStub();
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
            TYPESAFE_API_KEY: "e2e-ignored-key",
            TYPESAFE_BASE_URL: stub.url,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `trace: ${root.tracePath}\n${result.stderr}`).toBe(0);
      expect(withoutToolArguments(result.stdout)).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("openai/gpt-5.6-luna");
      expect(stub.requests).toHaveLength(0);
      expect(gateway.evaluationRequests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "FX_REVIEW_MODEL=typesafeai/jev ignores TYPESAFE_API_KEY and TYPESAFE_BASE_URL and stays on the gateway chat path",
    async () => {
      const root = createIsolatedRoot();
      const stub = startRecordingStub();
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
            FX_REVIEW_MODEL: "typesafeai/jev",
            TYPESAFE_API_KEY: "e2e-ignored-key",
            TYPESAFE_BASE_URL: stub.url,
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "500",
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `trace: ${root.tracePath}\n${result.stderr}`).toBe(0);
      expect(stub.requests, `trace: ${root.tracePath}`).toHaveLength(0);
      expect(gateway.evaluationRequests, `trace: ${root.tracePath}`).toHaveLength(0);
      expect(gateway.classifierRequests, `trace: ${root.tracePath}`).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("typesafeai/jev");
    },
    TIMEOUT,
  );

  test(
    "FX_REVIEW_MODEL=typesafe-ai/jev does not route to the gateway evaluation endpoint",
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
            FX_REVIEW_MODEL: "typesafe-ai/jev",
            TYPESAFE_API_KEY: undefined,
            TYPESAFE_BASE_URL: undefined,
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "500",
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `trace: ${root.tracePath}\n${result.stderr}`).toBe(0);
      expect(gateway.evaluationRequests, `trace: ${root.tracePath}`).toHaveLength(0);
      expect(gateway.classifierRequests, `trace: ${root.tracePath}`).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("typesafe-ai/jev");
    },
    TIMEOUT,
  );
});
