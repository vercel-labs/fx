import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { bunSpawnFx } from "./fx-spawn";
import {
  fakeGatewayFinalText,
  fakeShellRun,
  startFakeGateway,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const MODEL = "openai/gpt-5";
const EXECUTED_MARKER = "REVIEW_OVERRIDE_EXECUTED";
const JEV_NOTICE = "Jev is no longer available. fx uses its default safety check now.";
function expectFallback(r: { stdout: string; stderr: string }, g: ReturnType<typeof startFakeGateway>, n = 1) {
  expect(withoutToolArguments(r.stdout)).toContain(EXECUTED_MARKER);
  expect(g.classifierRequests).toHaveLength(n);
  expect(g.classifierRequests[0].headers.get("ai-language-model-id")).toBe("openai/gpt-5.6-luna");
  expect(r.stderr.split(JEV_NOTICE), r.stderr).toHaveLength(2);
  expect(JSON.stringify(g.classifierRequests.map((x) => [x.body, ...x.headers]))).not.toContain("e2e-ignored-key");
}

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

function readTrace(tracePath: string): string {
  return existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "(no trace written)";
}

function failureContext(root: IsolatedRoot, stderr = ""): string {
  const trace = readTrace(root.tracePath).trim();
  return [`trace:\n${trace || "(empty)"}`, stderr ? `stderr:\n${stderr}` : ""]
    .filter(Boolean)
    .join("\n");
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
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "500",
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, failureContext(root, result.stderr)).toBe(0);
      expect(withoutToolArguments(result.stdout), failureContext(root)).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests, failureContext(root)).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("openai/test-review-model");
      expect(stub.requests, failureContext(root)).toHaveLength(0);
      expect(gateway.evaluationRequests, failureContext(root)).toHaveLength(0);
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
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "500",
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, failureContext(root, result.stderr)).toBe(0);
      expect(withoutToolArguments(result.stdout), failureContext(root)).toContain(EXECUTED_MARKER);
      expect(gateway.classifierRequests, failureContext(root)).toHaveLength(1);
      expect(
        gateway.classifierRequests[0].headers.get("ai-language-model-id"),
      ).toBe("openai/gpt-5.6-luna");
      expect(stub.requests, failureContext(root)).toHaveLength(0);
      expect(gateway.evaluationRequests, failureContext(root)).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "FX_REVIEW_MODEL=typesafeai/jev falls back to default, notifies once, and ignores legacy env vars",
    async () => {
      const root = createIsolatedRoot();
      const stub = startRecordingStub();
      const gateway = startFakeGateway([
        fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`),
        fakeShellRun("cmd_2", "printf second"),
        fakeGatewayFinalText("Review unavailable, holding."),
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
      expect(result.code, failureContext(root, result.stderr)).toBe(0);
      expectFallback(result, gateway, 2);
      expect(stub.requests, failureContext(root)).toHaveLength(0);
      expect(gateway.evaluationRequests, failureContext(root)).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "FX_REVIEW_MODEL=typesafe-ai/jev falls back to the default gateway reviewer",
    async () => {
      const root = createIsolatedRoot();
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
            FX_REVIEW_MODEL: "typesafe-ai/jev",
            TYPESAFE_API_KEY: undefined,
            TYPESAFE_BASE_URL: undefined,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, failureContext(root, result.stderr)).toBe(0);
      expectFallback(result, gateway);
      expect(gateway.evaluationRequests, failureContext(root)).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "review_model in settings.json set to typesafeai/jev falls back and leaves settings untouched",
    async () => {
      const root = createIsolatedRoot({ review_model: "typesafeai/jev" });
      const before = readFileSync(join(root.home, ".fx", "settings.json"), "utf8");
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
            FX_REVIEW_MODEL: undefined,
            TYPESAFE_API_KEY: undefined,
            TYPESAFE_BASE_URL: undefined,
          }),
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, failureContext(root, result.stderr)).toBe(0);
      expectFallback(result, gateway);
      expect(gateway.evaluationRequests, failureContext(root)).toHaveLength(0);
      expect(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")).toBe(before);
    },
    TIMEOUT,
  );

  test("fx acp emits the fallback notice once across sessions", async () => {
    const root = createIsolatedRoot({ review_model: "typesafeai/jev" });
    const gateway = startFakeGateway([]);
    gateways.push(gateway);
    for (const notices of [true, false]) {
      const env = overrideEnv(root, gateway, { FX_REVIEW_MODEL: undefined });
      const proc = bunSpawnFx(["acp"], { cwd: root.workspace, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" });
      const send = (id: number, method: string, params: object) =>
        proc.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
      send(1, "initialize", { protocolVersion: 1, clientCapabilities: notices ? { session: { notices: {} } } : {} });
      send(2, "session/new", { cwd: root.workspace, mcpServers: [] });
      let [out, next] = ["", true];
      for await (const chunk of proc.stdout) {
        out += new TextDecoder().decode(chunk);
        if (next && out.includes('"id":2,"result"')) {
          next = false;
          send(3, "session/new", { cwd: root.workspace, mcpServers: [] });
          proc.stdin.end();
        }
      }
      const err = await new Response(proc.stderr).text();
      expect(await proc.exited, err).toBe(0);
      expect(out).toContain('"id":3,"result"');
      expect((notices ? out : err).split(JEV_NOTICE), out + err).toHaveLength(2);
      expect(notices ? err : out).not.toContain(JEV_NOTICE);
    }
  }, TIMEOUT);

  test("fuzz: FX_REVIEW_MODEL handles random removed and non-matching ids", async () => {
    const root = createIsolatedRoot();
    let seed = 0x20261228;
    const next = (n: number) => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % n);
    const prefixes = ["typesafeai/", "typesafe-ai/", "openai/", "typesafeai"];
    const ws = " \t";
    const replies = () => [fakeShellRun("cmd_1", `printf '%s' "${EXECUTED_MARKER}"`), fakeGatewayFinalText("ok")];
    for (let i = 0; i < 8; i++) {
      const removed = i % 4 < 2;
      const base = [...prefixes[i % 4]].map((c) => (next(2) ? c.toUpperCase() : c)).join("");
      const suffix = Array.from({ length: 4 }, () => String.fromCharCode(97 + next(26))).join("");
      const model = `${ws[next(2)].repeat(next(2))}${base}${suffix}${ws[next(2)].repeat(next(2))}`;
      const gw = startFakeGateway(replies());
      gateways.push(gw);
      const res = await runFx(["ask", "--auto", "--quiet", "--json", "Run."], {
        cwd: root.workspace,
        env: overrideEnv(root, gw, { FX_REVIEW_MODEL: model }),
        timeoutMs: TIMEOUT,
      });
      expect(res.code, res.stderr).toBe(0);
      if (removed) expectFallback(res, gw);
      else {
        expect(gw.classifierRequests[0].headers.get("ai-language-model-id")).toBe(model.trim());
        expect(res.stderr).not.toContain(JEV_NOTICE);
      }
    }
  }, TIMEOUT);
});
