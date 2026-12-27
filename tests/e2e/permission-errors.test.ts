import { describe, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, makeSkillFixtureRoot, runFx } from "../evals/eval-helpers";
import { parseToolResultJson } from "./tool-result-json";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { withoutCallDetails } from "./ask-tool-calls";

const TIMEOUT = 120_000;

type FxJson = {
  output: string;
  exit_code: number;
  tool_calls: Array<{ name: string; status: string }>;
};

type PermissionEcho = {
  type: string;
  tool_name: string;
  message: string;
  reason: string;
  denied: boolean;
};

function createSkillFixtureRoot() {
  const root = realpathSync(makeSkillFixtureRoot());
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  return { root, home, workspace };
}

function createIsolatedRoot(prefix: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home, { recursive: true });
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  return { root, home, workspace };
}

function parseFxJson(result: { stdout: string; stderr: string; code: number | null }): FxJson {
  if (result.code !== 0) {
    throw new Error(`fx exited ${result.code}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
  }
  return JSON.parse(result.stdout.trim()) as FxJson;
}

function executionDeniedReason(body: string, toolCallId: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const result = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((part) => part.type === "tool-result" && part.toolCallId === toolCallId);
  expect(result).toBeDefined();
  const output = result!.output as Record<string, unknown>;
  expect(output.type).toBe("execution-denied");
  expect(typeof output.reason).toBe("string");
  expect(output.value).toBeUndefined();
  return output.reason as string;
}

function permissionEnv(
  home: string,
  gateway: ReturnType<typeof startFakeGateway>,
) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "permission-error-fake-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
  };
}

async function waitForPaneExit(
  session: TmuxSession,
  expectedStatus: number,
) {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    const status = session.paneStatus();
    if (status.dead) {
      expect(status.status).toBe(expectedStatus);
      return;
    }
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for fx ask to exit.\n${await session.captureFullScrollback()}`,
  );
}

async function runTtyPromptPermissionsCase(
  outputMode: "json" | "quiet",
  decision: "approve" | "deny",
) {
  const root = createIsolatedRoot(
    `fx-${outputMode}-prompt-permissions-${decision}-`,
  );
  const marker = join(root.workspace, `${decision}-marker.txt`);
  const stdoutPath = join(root.root, `${decision}.stdout`);
  writeFileSync(
    join(root.home, ".fx", "settings.json"),
    JSON.stringify({ permission_mode: "ask", sandbox: "none" }),
  );
  writeFileSync(stdoutPath, "");
  const gateway = startFakeGateway([
    fakeShellRun(`${decision}_${outputMode}_call`, `touch ${JSON.stringify(marker)}`, {
      timeout_ms: 600_000,
    }),
    fakeGatewayFinalText(`${decision} ${outputMode} complete`),
  ]);
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: `${JSON.stringify(FX_BIN)} ask --${outputMode} --prompt-permissions --no-save "Run the exact ${outputMode} fixture." > ${JSON.stringify(stdoutPath)}`,
      cwd: root.workspace,
      env: permissionEnv(root.home, gateway),
      remainOnExit: true,
    });
    const prompt = await session.waitForText("Approve? [y/N]", TIMEOUT);
    expect(prompt).toContain("fx wants to run:");
    expect(existsSync(marker)).toBe(false);
    await session.sendText(decision === "approve" ? "y" : "n");
    await waitForPaneExit(session, 0);

    const stdout = readFileSync(stdoutPath, "utf8");
    expect(stdout).not.toContain("Approve? [y/N]");
    if (outputMode === "json") {
      const json = JSON.parse(stdout) as FxJson;
      expect(json.exit_code).toBe(0);
      expect(withoutCallDetails(json.tool_calls)).toContainEqual(
        expect.objectContaining({
          name: "shell",
          status: decision === "approve" ? "success" : "error",
        }),
      );
    } else {
      expect(stdout).toBe("");
    }
    expect(existsSync(marker)).toBe(decision === "approve");
    expect(gateway.requests).toHaveLength(2);
  } finally {
    if (session) await session.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}

describe("generic permission typed errors", () => {
  test(
    "a deny rule keyed by the tool name shell refuses a shell call by name and through toolbox",
    async () => {
      const root = createIsolatedRoot("fx-permission-tool-name-deny-");
      const direct = join(root.workspace, "direct-marker.txt");
      const carried = join(root.workspace, "toolbox-marker.txt");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("direct_shell", "shell", { action: "run", command: `touch ${JSON.stringify(direct)}`, timeout_ms: 600_000 }),
        fakeGatewayToolCall("toolbox_shell", "toolbox", {
          run: "shell",
          arguments: { action: "run", command: `touch ${JSON.stringify(carried)}`, timeout_ms: 600_000 },
        }),
        fakeGatewayFinalText("tool name deny observed"),
      ]);
      try {
        // The rule takes the shell tool out of the tools fx sends; a call of
        // it, by name or through toolbox, must be refused all the same.
        writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { shell: "deny" } }));
        const result = await runFx(["ask", "--json", "--no-save", "--auto", "Run both commands."], {
          cwd: root.workspace,
          env: permissionEnv(root.home, gateway),
          timeoutMs: TIMEOUT,
        });
        parseFxJson(result);
        expect(existsSync(direct)).toBe(false);
        expect(existsSync(carried)).toBe(false);
        expect(gateway.requests).toHaveLength(3);
        const tools = (JSON.parse(gateway.requests[0]!.body) as { tools?: Array<{ name?: string }> }).tools ?? [];
        expect(tools.map((tool) => tool.name)).not.toContain("shell");
        const last = gateway.requests[2]!.body;
        for (const id of ["direct_shell", "toolbox_shell"]) {
          const echo = parseToolResultJson<{ error: PermissionEcho }>(executionDeniedReason(last, id)).error;
          expect(echo.reason).toBe("policy_denied");
          expect(echo.denied).toBe(true);
        }
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a deny rule stops a shell call whose request wrapper is JSON text",
    async () => {
      const root = createIsolatedRoot("fx-permission-error-text-");
      const marker = join(root.workspace, "denied-marker.txt");
      const toolCallId = "permission_denied_text_call";
      const gateway = startFakeGateway([
        fakeGatewayToolCall(toolCallId, "shell", {
          request: JSON.stringify({ action: "run", command: `touch ${JSON.stringify(marker)}`, timeout_ms: 600_000 }),
        }),
        fakeGatewayFinalText("permission error observed"),
      ]);
      try {
        writeFileSync(
          join(root.home, ".fx", "settings.json"),
          JSON.stringify({
            workspaces: {
              [root.workspace]: {
                permission: {
                  bash: {
                    "touch *denied-marker.txt*": "deny",
                  },
                },
              },
            },
          }),
        );

        const result = await runFx(["ask", "--json", "--no-save", "--auto", "Run the denied command."], {
          cwd: root.workspace,
          env: {
            HOME: root.home,
            AI_GATEWAY_API_KEY: "permission-error-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          timeoutMs: TIMEOUT,
        });
        const json = parseFxJson(result);
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({
          name: "shell",
          status: "error",
          action: "run",
          error: {
            category: "rejected",
            code: "rejected",
          },
        });
        expect(existsSync(marker)).toBe(false);
        expect(gateway.requests).toHaveLength(2);

        const echo = parseToolResultJson<{ error: PermissionEcho }>(executionDeniedReason(gateway.requests[1]!.body, toolCallId)).error;
        expect(echo.type).toBe("tool_permission_denied");
        expect(echo.tool_name).toBe("shell");
        expect(echo.reason).toBe("policy_denied");
        expect(echo.denied).toBe(true);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "returns typed JSON for denied terminal",
    async () => {
      const root = createIsolatedRoot("fx-permission-error-");
      const marker = join(root.workspace, "denied-marker.txt");
      const toolCallId = "permission_denied_call";
      const gateway = startFakeGateway([
        fakeShellRun(toolCallId, `touch ${JSON.stringify(marker)}`, {
          timeout_ms: 600_000,
        }),
        fakeGatewayFinalText("permission error observed"),
      ]);
      try {
        writeFileSync(
          join(root.home, ".fx", "settings.json"),
          JSON.stringify({
            workspaces: {
              [root.workspace]: {
                permission: {
                  bash: {
                    "touch *denied-marker.txt*": "deny",
                  },
                },
              },
            },
          }),
        );

        const result = await runFx(["ask", "--json", "--no-save", "--auto", "Run the denied command."], {
          cwd: root.workspace,
          env: {
            HOME: root.home,
            AI_GATEWAY_API_KEY: "permission-error-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          timeoutMs: TIMEOUT,
        });
        const json = parseFxJson(result);
        expect(result.stderr).toBe('Running touch "./denied-marker.txt"\n');
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({
          name: "shell",
          status: "error",
          action: "run",
          error: {
            category: "rejected",
            code: "rejected",
          },
        });
        expect(existsSync(marker)).toBe(false);
        expect(gateway.requests).toHaveLength(2);

        const toolResult = parseToolResultJson<{ error: PermissionEcho }>(
          executionDeniedReason(gateway.requests[1]!.body, toolCallId),
        );
        const echo = toolResult.error;
        expect(echo.type).toBe("tool_permission_denied");
        expect(echo.tool_name).toBe("shell");
        expect(echo.message).toBe("Tool access was denied by configured policy");
        expect(echo.reason).toBe("policy_denied");
        expect(echo.denied).toBe(true);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "JSON prompt-permissions approval and denial preserve stdout and exact execution",
    async () => {
      for (const decision of ["approve", "deny"] as const) {
        await runTtyPromptPermissionsCase("json", decision);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "JSON prompt-permissions does not prompt after repeated advisory cautions",
    async () => {
      const root = createIsolatedRoot("fx-json-auto-prompt-permissions-");
      const markers = Array.from(
        { length: 4 },
        (_, index) => join(root.workspace, `auto-marker-${index + 1}.txt`),
      );
      const stdoutPath = join(root.root, "auto.stdout");
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "auto", sandbox: "none" }),
      );
      writeFileSync(stdoutPath, "");
      const gateway = startFakeGateway(
        [
          ...markers.map((marker, index) => (body?: string) => {
            if (index > 0) expect(body).toContain("review_caution");
            return fakeShellRun(
              `auto_call_${index + 1}`,
              `touch ${JSON.stringify(marker)}`,
              { timeout_ms: 600_000 },
            );
          }),
          fakeGatewayFinalText("Advisory cautions handled normally."),
        ],
        {
          classifierResponses: Array.from(
            { length: 4 },
            (_, index) => fakeGatewayHeldDecision(`auto_review_${index + 1}`),
          ),
        },
      );
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --json --prompt-permissions --no-save "Run the advisory caution fixture." > ${JSON.stringify(stdoutPath)}`,
          cwd: root.workspace,
          env: permissionEnv(root.home, gateway),
          remainOnExit: true,
        });
        await waitForPaneExit(session, 0);
        const scrollback = await session.captureFullScrollback();
        expect(scrollback).not.toContain("Approve? [y/N]");
        for (const marker of markers) expect(existsSync(marker)).toBe(false);
        expect(gateway.classifierRequests).toHaveLength(4);

        const stdout = readFileSync(stdoutPath, "utf8");
        expect(stdout).not.toContain("Approve? [y/N]");
        const json = JSON.parse(stdout) as FxJson;
        expect(json.output).toContain("Advisory cautions handled normally.");
        expect(json.tool_calls.filter((call) => call.status === "error")).toHaveLength(4);
        expect(json.tool_calls.filter((call) => call.status === "success")).toHaveLength(0);
        expect(gateway.requests).toHaveLength(5);
        expect(gateway.classifierRequests).toHaveLength(4);
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "quiet prompt-permissions approval and denial keep stdout empty",
    async () => {
      for (const decision of ["approve", "deny"] as const) {
        await runTtyPromptPermissionsCase("quiet", decision);
      }
    },
    TIMEOUT,
  );

  test(
    "JSON and quiet permission prompting remain fail-closed without a TTY or explicit opt in",
    async () => {
      const cases = [
        { mode: "json", args: ["--json"], optIn: false },
        { mode: "json", args: ["--json", "--prompt-permissions"], optIn: true },
        { mode: "quiet", args: ["--quiet"], optIn: false },
        { mode: "quiet", args: ["--quiet", "--prompt-permissions"], optIn: true },
      ] as const;

      for (const testCase of cases) {
        const root = createIsolatedRoot(
          `fx-${testCase.mode}-${testCase.optIn ? "opt-in" : "default"}-non-tty-`,
        );
        const marker = join(root.workspace, "must-not-run.txt");
        writeFileSync(
          join(root.home, ".fx", "settings.json"),
          JSON.stringify({ permission_mode: "ask", sandbox: "none" }),
        );
        const gateway = startFakeGateway([
          fakeShellRun("non_tty_call", `touch ${JSON.stringify(marker)}`, {
            timeout_ms: 600_000,
          }),
        ]);
        try {
          const result = await runFx(
            [
              "ask",
              ...testCase.args,
              "--no-save",
              "Run the non-TTY fixture.",
            ],
            {
              cwd: root.workspace,
              env: permissionEnv(root.home, gateway),
              timeoutMs: TIMEOUT,
            },
          );

          expect(result.timedOut).toBe(false);
          expect(result.code).toBe(1);
          expect(result.stderr).toContain("fx ask: this action needs your approval, and fx ask can't ask you\n");
          expect(result.stderr).not.toContain("reason=");
          expect(result.stderr).not.toContain("Approve? [y/N]");
          if (testCase.mode === "json") {
            const json = JSON.parse(result.stdout) as FxJson & {
              error: string;
            };
            expect(json.error).toBe("NonInteractivePermissionRequired");
          } else {
            expect(result.stdout).toBe("");
          }
          expect(gateway.requests).toHaveLength(1);
          expect(existsSync(marker)).toBe(false);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  describe("subagent shell run, interact, and stop obey mixed terminal and bash rules in ask and auto modes", () => {
    function toolResultText(body: string, callId: string): string | null {
      const parsed = JSON.parse(body) as {
        prompt?: Array<{ content?: unknown }>;
      };
      const part = (parsed.prompt ?? [])
        .flatMap((m) => (Array.isArray(m.content) ? m.content : []) as Array<Record<string, unknown>>)
        .find((p) => p.type === "tool-result" && p.toolCallId === callId);
      if (!part) return null;
      const out = part.output as { type?: string; value?: unknown } | undefined;
      if (!out) return JSON.stringify(part);
      return typeof out.value === "string" ? out.value : JSON.stringify(out);
    }

    type CaseSpec = {
      name: string;
      mode: "ask" | "auto";
      rules: Record<string, unknown>;
      steps: Array<{
        id: string;
        args: Record<string, unknown>;
        assertResult: (text: string) => void;
      }>;
      expectedClassifiers: number;
    };

    const cases: CaseSpec[] = [
      {
        name: "ask deny terminal allow bash",
        mode: "ask",
        rules: { terminal: { "*": "deny" }, bash: { "*": "allow" } },
        steps: [
          {
            id: "c1_run",
            args: { action: "run", command: "printf tst2262-ask-ok" },
            assertResult: (t) => {
              expect(t).toContain("tst2262-ask-ok");
              expect(t).not.toContain("Not executed");
            },
          },
        ],
        expectedClassifiers: 0,
      },
      {
        name: "auto deny terminal allow bash",
        mode: "auto",
        rules: { terminal: { "*": "deny" }, bash: { "*": "allow" } },
        steps: [
          {
            id: "c2_run",
            args: { action: "run", command: "printf tst2262-auto-ok" },
            assertResult: (t) => {
              expect(t).toContain("tst2262-auto-ok");
              expect(t).not.toContain("Not executed");
            },
          },
        ],
        expectedClassifiers: 0,
      },
      {
        name: "ask allow terminal deny bash",
        mode: "ask",
        rules: { terminal: { "*": "allow" }, bash: { "*": "deny" } },
        steps: [
          {
            id: "c3_run",
            args: { action: "run", command: "printf must-not-run" },
            assertResult: (t) => {
              expect(t).toContain("Not executed");
            },
          },
          {
            id: "c3_interact",
            args: { action: "interact", session_id: "missing-session", chars: "x\n" },
            assertResult: (t) => {
              expect(t).toContain("InvalidBackend");
              expect(t).not.toContain("Not executed");
            },
          },
          {
            id: "c3_stop",
            args: { action: "stop", session_id: "missing-session" },
            assertResult: (t) => {
              expect(t).toContain("ExecutionNotFound");
              expect(t).not.toContain("Not executed");
            },
          },
        ],
        expectedClassifiers: 0,
      },
      {
        name: "auto deny terminal unresolved bash",
        mode: "auto",
        rules: { terminal: { "*": "deny" } },
        steps: [
          {
            id: "c4_run",
            args: { action: "run", command: "printf tst2262-reviewed" },
            assertResult: (t) => {
              expect(t).toContain("tst2262-reviewed");
              expect(t).not.toContain("Not executed");
            },
          },
          {
            id: "c4_interact",
            args: { action: "interact", session_id: "missing-session", chars: "x\n" },
            assertResult: (t) => {
              expect(t).toContain("Not executed");
            },
          },
          {
            id: "c4_stop",
            args: { action: "stop", session_id: "missing-session" },
            assertResult: (t) => {
              expect(t).toContain("Not executed");
            },
          },
        ],
        expectedClassifiers: 1,
      },
    ];

    for (const spec of cases) {
      test(
        spec.name,
        async () => {
          const root = createIsolatedRoot("fx-b2262-subagent-shell-");
          mkdirSync(join(root.home, ".fx", "agents", "runner"), { recursive: true });
          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({
              sandbox: "none",
              permission_mode: spec.mode,
              permission: spec.rules,
            }),
          );
          writeFileSync(
            join(root.home, ".fx", "agents", "runner", "profile.json"),
            JSON.stringify({ description: "Runs shell commands", tools: ["shell"] }),
          );

          const seen: Record<string, string> = {};
          let releaseParent: (response: Response) => void = () => {};
          const parentHold = new Promise<Response>((resolve) => {
            releaseParent = resolve;
          });
          const gateway = startDynamicFakeGateway(
            async (body) => {
              if (body.includes("Subagent report (untrusted agent output")) {
                return fakeGatewayFinalText("PARENT_DONE");
              }
              const isParent =
                !body.includes("CHILD_SHELL_TASK") ||
                body.includes('"toolCallId":"start_child"');
              if (isParent) {
                if (body.includes('"toolCallId":"start_child"')) return parentHold;
                return fakeGatewayToolCall("start_child", "subagent", {
                  request: {
                    action: "message",
                    agent: "runner",
                    profile: "runner",
                    message: "CHILD_SHELL_TASK",
                  },
                });
              }
              for (const step of spec.steps) {
                const r = toolResultText(body, step.id);
                if (r !== null) seen[step.id] = r;
              }
              for (const step of spec.steps) {
                if (seen[step.id] === undefined) {
                  return fakeGatewayToolCall(step.id, "shell", step.args);
                }
              }
              releaseParent(fakeGatewayFinalText("PARENT_SENT"));
              return fakeGatewayFinalText("CHILD_DONE");
            },
            { classifierDecision: "clear" },
          );

          try {
            const result = await runFx(
              [
                "ask",
                "--json",
                ...(spec.mode === "auto" ? ["--auto"] : []),
                "Delegate shell steps.",
              ],
              {
                cwd: root.workspace,
                env: {
                  ...permissionEnv(root.home, gateway),
                  FX_PERMISSION_MODE: spec.mode,
                },
                timeoutMs: TIMEOUT,
              },
            );
            const parsed = parseFxJson(result);
            expect(parsed.exit_code).toBe(0);
            expect(gateway.classifierRequests).toHaveLength(spec.expectedClassifiers);
            for (const step of spec.steps) {
              expect(seen[step.id], `${spec.name} missing ${step.id}`).toBeDefined();
              step.assertResult(seen[step.id]!);
            }
          } finally {
            releaseParent(fakeGatewayFinalText("PARENT_ABORT"));
            gateway.stop();
            rmSync(root.root, { recursive: true, force: true });
          }
        },
        TIMEOUT,
      );
    }
  });

  function rawShellToolCallSse(id: string, command: string, rawTimeoutMs: string | null) {
    const timeoutField = rawTimeoutMs === null ? "" : `,"timeout_ms":${rawTimeoutMs}`;
    const event = `{"type":"tool-call","toolCallId":${JSON.stringify(id)},"toolName":"shell","input":{"action":"run","command":${JSON.stringify(command)},"profile":"clean","yield_time_ms":30000${timeoutField}}}`;
    const finish = `{"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"}}`;
    return new Response(`data: ${event}\n\ndata: ${finish}\n\ndata: [DONE]\n\n`, {
      headers: { "content-type": "text/event-stream" },
    });
  }

  test(
    "direct read-only shell command completes when timeout_ms exceeds max int64",
    async () => {
      const root = createIsolatedRoot("fx-large-timeout-");
      const traceLog = join(root.root, "trace.log");
      let called = false;
      const gateway = startDynamicFakeGateway((body) => {
        if (!called) {
          called = true;
          return rawShellToolCallSse("call_big_timeout", "pwd", "9223372036854775808");
        }
        expect(body).toContain(root.workspace);
        return fakeGatewayFinalText("LARGE_TIMEOUT_OK");
      });
      try {
        const result = await runFx(["ask", "--json", "Print working directory."], {
          cwd: root.workspace,
          env: {
            ...permissionEnv(root.home, gateway),
            FX_TRACE_LOG: traceLog,
          },
          timeoutMs: TIMEOUT,
        });
        expect(result.code, `trace=${traceLog}\nstderr=${result.stderr}`).toBe(0);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("LARGE_TIMEOUT_OK");
        expect(existsSync(join(root.home, ".fx", "diagnostics", "last-crash.jsonl"))).toBe(false);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "outside fuzz (fixed seed): large shell timeout_ms values above max int64 never crash fx",
    async () => {
      const SEED = 6282026;
      let state = SEED;
      const nextU32 = (): number => {
        state = (state + 0x6d2b79f5) | 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const base = 1n << 63n;
      const mask = (1n << 63n) - 1n;
      const values: Array<string | null> = [
        null,
        "9223372036854775808",
        "18446744073709551615",
      ];
      for (let i = 0; i < 4; i += 1) {
        const hi = BigInt(nextU32());
        const lo = BigInt(nextU32());
        values.push((base + (((hi << 32n) | lo) & mask)).toString());
      }
      const root = createIsolatedRoot("fx-large-timeout-fuzz-");
      const traceLog = join(root.root, "trace.log");
      let step = 0;
      const gateway = startDynamicFakeGateway(() => {
        if (step < values.length) {
          const raw = values[step]!;
          const id = `call_fuzz_timeout_${step}`;
          step += 1;
          return rawShellToolCallSse(id, "pwd", raw);
        }
        return fakeGatewayFinalText("FUZZ_TIMEOUT_OK");
      });
      try {
        const result = await runFx(
          ["ask", "--json", "--timeout", "9223372036854776", "Check directory with large timeouts."],
          {
            cwd: root.workspace,
            env: {
              ...permissionEnv(root.home, gateway),
              FX_TRACE_LOG: traceLog,
            },
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code, `seed=${SEED} trace=${traceLog}\nstderr=${result.stderr}`).toBe(0);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("FUZZ_TIMEOUT_OK");
        expect(step).toBe(values.length);
        expect(parsed.tool_calls.map((c) => c.status), `seed=${SEED}`).toEqual(values.map(() => "success"));
        const rawParsed = JSON.parse(result.stdout.trim()) as {
          tool_calls: Array<{ result?: { text?: string } }>;
        };
        for (let i = 0; i < values.length; i += 1) {
          expect(rawParsed.tool_calls[i]?.result?.text ?? "", `seed=${SEED} i=${i} timeout=${values[i]}`).toContain(
            root.workspace,
          );
        }
        expect(existsSync(join(root.home, ".fx", "diagnostics", "last-crash.jsonl"))).toBe(false);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  describe("terminal shell path permission rules", () => {
    test(
      "bash allow rule does not run a custom executable shell path in tty mode",
      async () => {
        const root = createIsolatedRoot("fx-shell-allow-tty-");
        const tracePath = join(root.root, "trace.log");
        try {
          const customBash = join(root.workspace, "bash");
          const customZsh = join(root.workspace, "zsh");
          const linkedDir = join(root.workspace, "linked");
          mkdirSync(linkedDir, { recursive: true });
          const linkedBash = join(linkedDir, "bash");
          const markerBash = join(root.workspace, "ran-bash.txt");
          const markerZsh = join(root.workspace, "ran-zsh.txt");
          writeFileSync(customBash, `#!/bin/sh\necho ran > "${markerBash}"\n`);
          chmodSync(customBash, 0o755);
          writeFileSync(customZsh, `#!/bin/sh\necho ran > "${markerZsh}"\n`);
          chmodSync(customZsh, 0o755);
          if (existsSync("/bin/bash")) symlinkSync("/bin/bash", linkedBash);

          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({ permission: { bash: { "echo ok": "allow" } } }),
          );

          const runTty = async (shellPath: string, modeFlag: "--ask" | "--yolo", id: string) => {
            let step = 0;
            const gateway = startDynamicFakeGateway(() =>
              ++step === 1
                ? fakeGatewayToolCall(id, "shell", {
                    action: "run",
                    tty: true,
                    command: "echo ok",
                    shell: { kind: "executable", path: shellPath, clean_start: true },
                    yield_time_ms: 5000,
                  })
                : fakeGatewayFinalText("done"),
            );
            try {
              const result = await runFx(["ask", "--json", modeFlag, "run"], {
                cwd: root.workspace,
                env: {
                  ...permissionEnv(root.home, gateway),
                  FX_TRACE_LOG: tracePath,
                  FX_TRACE_SCOPES: "permission,shell,tool",
                },
                timeoutMs: TIMEOUT,
              });
              const json = JSON.parse(result.stdout.trim()) as FxJson & { error?: string };
              return { code: result.code, json, requests: gateway.requests.map((r) => r.body) };
            } finally {
              gateway.stop();
            }
          };

          const expectBlocked = (res: Awaited<ReturnType<typeof runTty>>, callId: string, label: string) => {
            if (res.code === 0) {
              executionDeniedReason(res.requests[1]!, callId);
            } else {
              expect(res.code, `${label} (trace: ${tracePath})`).toBe(1);
              expect(res.json.error, `${label} (trace: ${tracePath})`).toBe("NonInteractivePermissionRequired");
            }
          };

          const bashRes = await runTty(customBash, "--ask", "custom_bash");
          expect(existsSync(markerBash), `custom bash ran (trace: ${tracePath})`).toBe(false);
          expectBlocked(bashRes, "custom_bash", "custom bash");

          const zshRes = await runTty(customZsh, "--ask", "custom_zsh");
          expect(existsSync(markerZsh), `custom zsh ran (trace: ${tracePath})`).toBe(false);
          expectBlocked(zshRes, "custom_zsh", "custom zsh");

          if (existsSync(linkedBash)) {
            const linkedRes = await runTty(linkedBash, "--ask", "linked_bash");
            expectBlocked(linkedRes, "linked_bash", "linked bash");
            // A non-system shell path still works when explicitly permitted.
            const yoloLinked = await runTty(linkedBash, "--yolo", "yolo_linked_bash");
            expect(yoloLinked.code, `yolo linked bash (trace: ${tracePath})`).toBe(0);
            expect(yoloLinked.json.tool_calls[0]?.status).toBe("success");
          }

          if (existsSync("/bin/bash")) {
            const sysRes = await runTty("/bin/bash", "--ask", "sys_bash");
            expect(sysRes.code, `system bash (trace: ${tracePath})`).toBe(0);
            expect(sysRes.json.tool_calls[0]?.status).toBe("success");
          }

          // An allow rule for a custom shell does not override an earlier deny rule.
          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({ permission: { bash: { "*": "deny", "echo ok": "allow" } } }),
          );
          const denyRes = await runTty(customBash, "--ask", "deny_stays");
          expect(existsSync(markerBash)).toBe(false);
          expectBlocked(denyRes, "deny_stays", "deny stays");
        } finally {
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "bash allow rule ignores custom shell paths across seeded tty cases",
      async () => {
        const mulberry32 = (seed: number) => {
          let a = seed >>> 0;
          return () => {
            a = (a + 0x6d2b79f5) >>> 0;
            let t = Math.imul(a ^ (a >>> 15), 1 | a);
            t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
            return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
          };
        };
        const rng = mulberry32(0x5072b454);
        const root = createIsolatedRoot("fx-shell-allow-fuzz-");
        const tracePath = join(root.root, "trace.log");
        try {
          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({ permission: { bash: { "echo *": "allow" } } }),
          );
          for (let i = 0; i < 12; i += 1) {
            const useZsh = rng() < 0.5;
            const useSymlink = rng() < 0.5;
            const cleanStart = rng() < 0.5;
            const name = useZsh ? "zsh" : "bash";
            const dir = join(root.workspace, `d${i}`, rng() < 0.5 ? "bin" : "sub");
            mkdirSync(dir, { recursive: true });
            const marker = join(dir, "ran.txt");
            const shellPath = join(dir, name);
            const scriptPath = useSymlink ? join(dir, "impl.sh") : shellPath;
            writeFileSync(scriptPath, `#!/bin/sh\necho ran > "${marker}"\n`);
            chmodSync(scriptPath, 0o755);
            if (useSymlink) symlinkSync("impl.sh", shellPath);

            const callId = `seed_${i}`;
            let step = 0;
            const gateway = startDynamicFakeGateway(() =>
              ++step === 1
                ? fakeGatewayToolCall(callId, "shell", {
                    action: "run",
                    tty: true,
                    command: "echo ok",
                    shell: { kind: "executable", path: shellPath, clean_start: cleanStart },
                    yield_time_ms: 5000,
                  })
                : fakeGatewayFinalText("done"),
            );
            try {
              const result = await runFx(["ask", "--json", "--ask", "run"], {
                cwd: root.workspace,
                env: {
                  ...permissionEnv(root.home, gateway),
                  FX_TRACE_LOG: tracePath,
                  FX_TRACE_SCOPES: "permission,shell,tool",
                },
                timeoutMs: TIMEOUT,
              });
              const json = JSON.parse(result.stdout.trim()) as FxJson & { error?: string };
              expect(existsSync(marker), `trial=${i} path=${shellPath} trace=${tracePath}`).toBe(false);
              expect(result.code, `trial=${i} trace=${tracePath}`).toBe(1);
              expect(json.error, `trial=${i} trace=${tracePath}`).toBe("NonInteractivePermissionRequired");
            } finally {
              gateway.stop();
            }
          }
        } finally {
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  });

  describe("ask-safe-labels terminal output safety", () => {
    const PROMPT_TIMEOUT = 20_000;
    const UNSAFE_LABEL_RE = /[\x00-\x1f\x7f\u0080-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/;
    const UNSAFE_NOTICE_RE = /[\x00-\x08\x0b-\x1f\x7f\u0080-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/;

    function mulberry32(seed: number) {
      let a = seed >>> 0;
      return () => {
        a = (a + 0x6d2b79f5) >>> 0;
        let t = Math.imul(a ^ (a >>> 15), 1 | a);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
    }

    function shellQuote(value: string): string {
      return `'${value.replaceAll("'", `'\\''`)}'`;
    }

    function expectNoUnsafeBytes(buf: Buffer, kind: "label" | "notice", context: string) {
      const text = buf.toString("utf8");
      const re = kind === "label" ? UNSAFE_LABEL_RE : UNSAFE_NOTICE_RE;
      const match = re.exec(text);
      if (match) {
        const cp = match[0]!.codePointAt(0)!.toString(16).padStart(4, "0");
        throw new Error(`${context}: unsafe ${kind} codepoint U+${cp} (hex=${buf.toString("hex")})`);
      }
      if (buf.includes(0x1b) || buf.includes(0x07) || buf.includes(0x0d) || buf.includes(0x00) || buf.includes(0x7f)) {
        throw new Error(`${context}: raw C0/DEL control byte in ${kind} (hex=${buf.toString("hex")})`);
      }
    }

    async function runPromptCapture(
      prefix: string,
      settings: Record<string, unknown>,
      buildCall: (root: { root: string; home: string; workspace: string }) => ReturnType<typeof fakeGatewayToolCall>,
    ): Promise<{ stderr: Buffer; stdout: string; tracePath: string }> {
      const root = createIsolatedRoot(prefix);
      const tracePath = join(root.root, "trace.log");
      const stdoutPath = join(root.root, "ask.stdout");
      const stderrPath = join(root.root, "ask.stderr");
      const fifoPath = join(root.root, "ask.fifo");
      writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify(settings));
      writeFileSync(stdoutPath, "");
      writeFileSync(stderrPath, "");
      const toolCall = buildCall(root);
      const gateway = startFakeGateway([toolCall, fakeGatewayFinalText("done")]);
      let session: TmuxSession | null = null;
      try {
        const cmd = [
          "/bin/sh -c",
          shellQuote(
            'mkfifo "$1"; tee "$2" < "$1" >&2 & tp=$!; "$3" ask --quiet --prompt-permissions --no-save "Run the fixture tool." > "$4" 2> "$1"; rc=$?; wait "$tp"; exit "$rc"',
          ),
          "sh",
          shellQuote(fifoPath),
          shellQuote(stderrPath),
          shellQuote(FX_BIN),
          shellQuote(stdoutPath),
        ].join(" ");
        session = await TmuxSession.create({
          cmd,
          cwd: root.workspace,
          env: {
            ...permissionEnv(root.home, gateway),
            FX_SOUND: "0",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "permission,cli_ask,tool",
          },
          remainOnExit: true,
        });
        await session.waitForText("Approve? [y/N]", PROMPT_TIMEOUT);
        await session.sendText("n");
        await waitForPaneExit(session, 0);
        return {
          stderr: readFileSync(stderrPath),
          stdout: readFileSync(stdoutPath, "utf8"),
          tracePath,
        };
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    }

    function extractPromptLabel(stderr: Buffer, context: string): Buffer {
      const startMarker = Buffer.from("fx wants to run:\n  ", "utf8");
      const endMarker = Buffer.from("\n\nApprove? [y/N] ", "utf8");
      const start = stderr.indexOf(startMarker);
      const end = stderr.indexOf(endMarker, start === -1 ? 0 : start + startMarker.length);
      if (start === -1 || end === -1) {
        throw new Error(`${context}: missing prompt markers in stderr hex=${stderr.toString("hex")}`);
      }
      return stderr.subarray(start + startMarker.length, end);
    }

    test(
      "ask-safe-labels: notice stderr escapes control, C1, and bidi bytes",
      async () => {
        const root = createSkillFixtureRoot();
        const tracePath = join(root.root, "trace.log");
        const gateway = startFakeGateway([fakeGatewayFinalText("ok")]);
        try {
          const badSkill = join(root.home, ".fx", "skills", "bad\x1b[31m\x07\r\u009b\x7f\u202eskill");
          mkdirSync(badSkill, { recursive: true });
          writeFileSync(join(badSkill, "SKILL.md"), "not valid frontmatter");
          const result = await runFx(["ask", "--no-save", "Say hello."], {
            cwd: root.workspace,
            env: {
              ...permissionEnv(root.home, gateway),
              FX_SOUND: "0",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "cli_ask,skills",
            },
            timeoutMs: TIMEOUT,
          });
          expect(result.code, `trace=${tracePath} stderr=${result.stderr}`).toBe(0);
          const noticePrefix = "[notice] skill discovery warning:";
          expect(result.stderr, `trace=${tracePath}`).toContain(noticePrefix);
          const idx = result.stderr.indexOf(noticePrefix);
          const noticeEnd = result.stderr.indexOf("\n", idx);
          const noticeLine = result.stderr.slice(idx, noticeEnd === -1 ? undefined : noticeEnd);
          expectNoUnsafeBytes(Buffer.from(noticeLine, "utf8"), "notice", `notice line trace=${tracePath}`);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test.skipIf(!tmuxAvailable())(
      "ask-safe-labels: interactive prompt escapes control bytes in tool arguments",
      async () => {
        const settings = {
          permission_mode: "ask",
          sandbox: "none",
          permission: { grep_files: "ask", glob_files: "ask", read_file: "ask" },
        };
        const cases: Array<{
          name: string;
          build: (root: { root: string; home: string; workspace: string }) => ReturnType<typeof fakeGatewayToolCall>;
        }> = [
          {
            name: "grep_pattern_controls",
            build: () =>
              fakeGatewayToolCall("grep_ctrl", "grep_files", {
                pattern: "needle\x1b[31m\x07\r\u009b\x7f\u202eend",
              }),
          },
          {
            name: "glob_pattern_controls",
            build: () =>
              fakeGatewayToolCall("glob_ctrl", "glob_files", {
                pattern: "*.ts\x1b[31m\x07\r\u009b\x7f\u202e",
              }),
          },
          {
            name: "read_file_path_controls",
            build: (root) => {
              const outside = join(root.root, "out");
              mkdirSync(outside, { recursive: true });
              const target = join(outside, "a\x1b[31m\x07\r\u009b\x7f\u202eb.txt");
              writeFileSync(target, "sample");
              return fakeGatewayToolCall("read_ctrl", "read_file", { path: target });
            },
          },
        ];
        const errors: string[] = [];
        for (const item of cases) {
          const { stderr, tracePath } = await runPromptCapture(`fx-safe-prompt-${item.name}-`, settings, item.build);
          try {
            const label = extractPromptLabel(stderr, `${item.name} trace=${tracePath}`);
            expectNoUnsafeBytes(label, "label", `${item.name} trace=${tracePath}`);
          } catch (err) {
            errors.push(String(err));
          }
        }
        expect(errors).toEqual([]);
      },
      TIMEOUT,
    );

    test.skipIf(!tmuxAvailable())(
      "ask-safe-labels: interactive prompt redacts URL query secrets",
      async () => {
        const settings = {
          permission_mode: "ask",
          sandbox: "none",
          permission: { web_fetch: "ask" },
        };
        const { stderr, tracePath } = await runPromptCapture("fx-safe-prompt-url-", settings, () =>
          fakeGatewayToolCall("fetch_token", "web_fetch", {
            url: "https://example.com/path?token=tok_example_1&q=ok",
          }),
        );
        const label = extractPromptLabel(stderr, `web_fetch_token trace=${tracePath}`).toString("utf8");
        expect(label, `trace=${tracePath}`).not.toContain("tok_example_1");
        expect(label, `trace=${tracePath}`).toBe("web_fetch https://example.com/path?token=[redacted]&q=ok");
      },
      TIMEOUT,
    );

    test.skipIf(!tmuxAvailable())(
      "ask-safe-labels: seeded outside fuzz over interactive prompt and notice stderr",
      async () => {
        const rng = mulberry32(0x20261227);
        const promptTokens = ["tok", "\x1b[31m", "\x07", "\r", "\u009b", "\x7f", "\u202e", "\u061c", "_x"];
        const settings = {
          permission_mode: "ask",
          sandbox: "none",
          permission: { grep_files: "ask", glob_files: "ask", read_file: "ask" },
        };
        const failures: string[] = [];
        for (let i = 0; i < 6; i += 1) {
          let payload = `s${i}_`;
          const n = 2 + Math.floor(rng() * 3);
          for (let j = 0; j < n; j += 1) {
            payload += promptTokens[Math.floor(rng() * promptTokens.length)]!;
          }
          payload += promptTokens[1 + Math.floor(rng() * (promptTokens.length - 2))]!;
          const kind = i % 3;
          const { stderr, tracePath } = await runPromptCapture(`fx-safe-fuzz-${i}-`, settings, (root) => {
            if (kind === 0) return fakeGatewayToolCall(`fuzz_${i}`, "grep_files", { pattern: payload });
            if (kind === 1) return fakeGatewayToolCall(`fuzz_${i}`, "glob_files", { pattern: payload });
            const outside = join(root.root, "out");
            mkdirSync(outside, { recursive: true });
            const target = join(outside, `${payload}.txt`);
            writeFileSync(target, "sample");
            return fakeGatewayToolCall(`fuzz_${i}`, "read_file", { path: target });
          });
          try {
            const label = extractPromptLabel(stderr, `prompt_trial=${i} trace=${tracePath}`);
            expectNoUnsafeBytes(label, "label", `prompt_trial=${i} trace=${tracePath}`);
          } catch (err) {
            failures.push(String(err));
          }
        }
        const noticeTokens = ["n", "\x1b[31m", "\u009b", "\u202e", "\u061c", "\u2066"];
        for (let i = 0; i < 4; i += 1) {
          const root = createSkillFixtureRoot();
          const tracePath = join(root.root, "trace.log");
          const gateway = startFakeGateway([fakeGatewayFinalText("ok")]);
          try {
            const token = noticeTokens[2 + Math.floor(rng() * (noticeTokens.length - 2))]!;
            const badSkill = join(root.home, ".fx", "skills", `sk${i}_\x1b_${token}_end`);
            mkdirSync(badSkill, { recursive: true });
            writeFileSync(join(badSkill, "SKILL.md"), "not valid frontmatter");
            const result = await runFx(["ask", "--no-save", "hi"], {
              cwd: root.workspace,
              env: {
                ...permissionEnv(root.home, gateway),
                FX_SOUND: "0",
                FX_TRACE_LOG: tracePath,
                FX_TRACE_SCOPES: "cli_ask,skills",
              },
              timeoutMs: TIMEOUT,
            });
            expect(result.code, `notice_trial=${i} trace=${tracePath}`).toBe(0);
            const idx = result.stderr.indexOf("[notice] ");
            const end = idx === -1 ? -1 : result.stderr.indexOf("\n", idx);
            const line = idx === -1 ? "" : result.stderr.slice(idx, end === -1 ? undefined : end);
            expect(line.length, `notice_trial=${i} trace=${tracePath}`).toBeGreaterThan(0);
            expectNoUnsafeBytes(Buffer.from(line, "utf8"), "notice", `notice_trial=${i} trace=${tracePath}`);
          } catch (err) {
            failures.push(String(err));
          } finally {
            gateway.stop();
            rmSync(root.root, { recursive: true, force: true });
          }
        }
        expect(failures).toEqual([]);
      },
      TIMEOUT,
    );
  });
});
