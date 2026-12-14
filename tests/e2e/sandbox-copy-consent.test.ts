import { afterEach, describe, expect, test } from "bun:test";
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
import { join } from "node:path";
import { FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText as finalText,
  fakeGatewayToolCall as toolCall,
  type FakeGatewayResponse,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway as startGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const REMOTE_NOT_IN_BUILD =
  "fx did not run this command: sandbox provider 'vercel' is not set up yet. Run `fx sandbox setup` to list choices, then `fx sandbox setup --choice <key>=<value>` to link it.";
const DECLINED_TEXT =
  "fx did not run this command: the person declined copying this repository to a sandbox on vercel. Do not retry in this turn.";

type IsolatedRoot = {
  root: string;
  home: string;
  fxHome: string;
  workspace: string;
};

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
let activeSession: TmuxSession | null = null;

afterEach(async () => {
  if (activeSession) {
    await activeSession.kill();
    activeSession = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createRoot(
  sandboxConfig: Record<string, unknown> | null,
  permissionMode: "ask" | "auto" | "full-access" = "ask",
): IsolatedRoot {
  const tempRoot = existsSync("/private/tmp") ? "/private/tmp" : tmpdir();
  const root = realpathSync(mkdtempSync(join(tempRoot, "fx-copy-consent-e2e-")));
  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const workspace = join(root, "workspace");
  mkdirSync(join(fxHome, "sandbox"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(fxHome, "settings.json"),
    JSON.stringify({
      permission_mode: permissionMode,
      experimental: { sandbox_execution: true },
    }),
  );
  if (sandboxConfig !== null) {
    writeFileSync(
      join(fxHome, "sandbox", "config.json"),
      `${JSON.stringify(sandboxConfig, null, 2)}\n`,
    );
  }
  roots.push(root);
  return {
    root,
    home: realpathSync(home),
    fxHome: realpathSync(fxHome),
    workspace: realpathSync(workspace),
  };
}

function startFakeGateway(responses: FakeGatewayResponse[]) {
  const gw = startGateway(responses);
  gateways.push(gw);
  return gw;
}

function gatewayEnv(
  root: IsolatedRoot,
  gateway: { baseUrl: string; chatUrl: string },
  overrides: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    FX_HOME: root.fxHome,
    AI_GATEWAY_API_KEY: "fake-copy-consent-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    ...overrides,
  };
}

function toolResultTextFromRequest(body: string, callId: string): string {
  const parsed = JSON.parse(body) as {
    prompt?: Array<{ role?: string; content?: unknown }>;
  };
  const parts = (parsed.prompt ?? []).flatMap((m) =>
    Array.isArray(m.content) ? m.content : [],
  ) as Array<Record<string, unknown>>;
  const result = parts.find(
    (part) => part.type === "tool-result" && part.toolCallId === callId,
  );
  if (!result) return "";
  const output = result.output;
  if (typeof output === "string") return output;
  if (output && typeof output === "object" && "value" in output) {
    const val = (output as { value?: unknown }).value;
    return typeof val === "string" ? val : JSON.stringify(val);
  }
  return JSON.stringify(output);
}

describe("sandbox copy consent E2E", () => {
  test(
    "headless fx ask: uncovered refuses E7 naming folder; covered ends in PR 1 refusal",
    async () => {
      const uncovered = createRoot({
        rules: [{ command: "zig build*", runner: "remote" }],
      });
      const gw1 = startFakeGateway([
        toolCall("call_uncovered", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("done-uncovered"),
      ]);
      const res1 = await runFx(["ask", "run remote build"], {
        cwd: uncovered.workspace,
        env: gatewayEnv(uncovered, gw1, { FX_PERMISSION_MODE: "ask" }),
        timeoutMs: TIMEOUT,
      });
      expect(res1.code).toBe(0);
      expect(res1.stdout).toContain("done-uncovered");
      expect(gw1.requests.length).toBe(2);
      const toolOut1 = toolResultTextFromRequest(gw1.requests[1]!.body, "call_uncovered");
      expect(toolOut1).toContain(uncovered.workspace);
      expect(toolOut1).toContain("cannot ask here");

      const covered = createRoot({
        rules: [{ command: "zig build*", runner: "remote" }],
      });
      writeFileSync(
        join(covered.fxHome, "sandbox", "config.json"),
        `${JSON.stringify({ copy: [covered.workspace], rules: [{ command: "zig build*", runner: "remote" }] })}\n`,
      );
      const gw2 = startFakeGateway([
        toolCall("call_covered", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("done-covered"),
      ]);
      const res2 = await runFx(["ask", "run remote build"], {
        cwd: covered.workspace,
        env: gatewayEnv(covered, gw2, { FX_PERMISSION_MODE: "ask" }),
        timeoutMs: TIMEOUT,
      });
      expect(res2.code).toBe(0);
      expect(res2.stdout).toContain("done-covered");
      const toolOut2 = toolResultTextFromRequest(gw2.requests[1]!.body, "call_covered");
      expect(toolOut2).toContain(REMOTE_NOT_IN_BUILD);
    },
    TIMEOUT,
  );

  test(
    "person-only rules headless: auto reviewer, full-access, and chat text 'yes' never grant copy consent",
    async () => {
      for (const scenario of [
        { mode: "auto" as const, prompt: "run zig build remotely", callId: "call_auto" },
        { mode: "full-access" as const, prompt: "run zig build remotely", callId: "call_yolo" },
        { mode: "ask" as const, prompt: "yes", callId: "call_chat_yes" },
      ]) {
        const root = createRoot(
          { rules: [{ command: "zig build*", runner: "remote" }] },
          scenario.mode,
        );
        let sawReviewCall = false;
        let step = 0;
        const gw = startDynamicFakeGateway((body) => {
          if (body.includes("security reviewer") || body.includes("prompt_injection")) {
            sawReviewCall = true;
            return finalText('{"risk":"low","decision":"clear","rationale":"clear"}');
          }
          step += 1;
          if (step === 1) {
            return toolCall(scenario.callId, "shell", {
              action: "run",
              command: "zig build",
              runner: "remote",
            });
          }
          return finalText(`done-${scenario.callId}`);
        });
        gateways.push(gw);
        const res = await runFx(["ask", scenario.prompt], {
          cwd: root.workspace,
          env: gatewayEnv(root, gw, { FX_PERMISSION_MODE: scenario.mode }),
          timeoutMs: TIMEOUT,
        });
        expect(res.code).toBe(0);
        expect(sawReviewCall).toBe(false);
        expect(gw.requests.length).toBe(2);
        const toolOut = toolResultTextFromRequest(gw.requests[1]!.body, scenario.callId);
        expect(toolOut).toContain(root.workspace);
        expect(toolOut).toContain("cannot ask here");
      }
    },
    TIMEOUT,
  );

  test(
    "subagent refuses E10 naming folder and parent cannot answer copy consent",
    async () => {
      const root = createRoot(
        { rules: [{ command: "zig build*", runner: "remote" }] },
        "full-access",
      );
      let childToolResult = "";
      let mainStep = 0;
      let childStep = 0;
      const gw = startDynamicFakeGateway((body) => {
        const isChild = body.includes("run-remote-from-child") && !body.includes("delegate remote build");
        if (isChild) {
          childStep += 1;
          if (childStep === 1) {
            return toolCall("child_remote", "shell", {
              action: "run",
              command: "zig build",
              runner: "remote",
            });
          }
          childToolResult = toolResultTextFromRequest(body, "child_remote");
          return finalText(`child saw: ${childToolResult}`);
        }
        mainStep += 1;
        if (mainStep === 1) {
          return toolCall("start_child", "subagent", {
            action: "message",
            agent: "helper",
            message: "run-remote-from-child",
          });
        }
        if (mainStep === 2) {
          return toolCall("wait_child", "subagent", { action: "wait" });
        }
        return finalText("parent-done");
      });
      gateways.push(gw);

      const res = await runFx(["ask", "delegate remote build"], {
        cwd: root.workspace,
        env: gatewayEnv(root, gw, { FX_PERMISSION_MODE: "full-access" }),
        timeoutMs: TIMEOUT,
      });
      expect(res.code).toBe(0);
      expect(childToolResult).toContain(root.workspace);
      expect(childToolResult).toContain("sub-agent cannot ask");
      const savedConfig = JSON.parse(readFileSync(join(root.fxHome, "sandbox", "config.json"), "utf8"));
      expect(savedConfig.copy).toBeUndefined();
    },
    TIMEOUT,
  );

  test(
    "ACP without forms refuses E7; ACP with forms asks Yes/No, declines for the turn, and writes copy on Yes",
    async () => {
      async function runAcpSession(
        root: IsolatedRoot,
        gateway: { baseUrl: string; chatUrl: string },
        withForms: boolean,
        onElicitation?: (params: Record<string, unknown>) => Record<string, unknown>,
      ) {
        const proc = spawnFx(["acp"], {
          cwd: root.workspace,
          env: fxChildEnv(gatewayEnv(root, gateway, { FX_PERMISSION_MODE: "full-access" })),
          stdio: ["pipe", "pipe", "pipe"],
        });
        const queue = new LineQueue();
        let buf = "";
        proc.stdout!.on("data", (chunk: Buffer) => {
          buf += chunk.toString("utf8");
          let nl = buf.indexOf("\n");
          while (nl >= 0) {
            const line = buf.slice(0, nl).trim();
            buf = buf.slice(nl + 1);
            if (line.length > 0) queue.push(line);
            nl = buf.indexOf("\n");
          }
        });
        const send = (msg: object) => {
          proc.stdin!.write(`${JSON.stringify(msg)}\n`);
        };
        const elicitationParams: Array<Record<string, unknown>> = [];
        let nextId = 1;
        const request = async (method: string, params: object) => {
          const id = nextId++;
          send({ jsonrpc: "2.0", id, method, params });
          while (true) {
            const raw = await queue.next(TIMEOUT);
            const msg = JSON.parse(raw) as Record<string, unknown>;
            if (msg.method === "elicitation/create" && msg.id !== undefined) {
              const p = (msg.params ?? {}) as Record<string, unknown>;
              elicitationParams.push(p);
              const reply = onElicitation ? onElicitation(p) : { action: "decline" };
              send({ jsonrpc: "2.0", id: msg.id, result: reply });
              continue;
            }
            if (msg.id === id) return msg;
          }
        };
        try {
          const initResp = await request("initialize", {
            protocolVersion: 1,
            clientCapabilities: withForms ? { elicitation: { form: {} } } : {},
          });
          expect(initResp.error).toBeUndefined();
          const newResp = await request("session/new", {
            cwd: root.workspace,
            mcpServers: [],
          });
          expect(newResp.error).toBeUndefined();
          const sessionId = (newResp.result as { sessionId: string }).sessionId;
          return {
            sessionId,
            elicitationParams,
            prompt: (text: string) =>
              request("session/prompt", {
                sessionId,
                prompt: [{ type: "text", text }],
              }),
            close: async () => {
              proc.stdin!.end();
              await new Promise<void>((resolve) => {
                proc.once("exit", () => resolve());
                setTimeout(() => {
                  proc.kill("SIGKILL");
                  resolve();
                }, 3000);
              });
            },
          };
        } catch (err) {
          proc.kill("SIGKILL");
          throw err;
        }
      }

      // 1) ACP client without form elicitation -> refuses E7 naming folder.
      const noFormRoot = createRoot(
        { rules: [{ command: "zig build*", runner: "remote" }] },
        "full-access",
      );
      const gwNoForm = startFakeGateway([
        toolCall("acp_no_form", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("done-no-form"),
      ]);
      const clientNoForm = await runAcpSession(noFormRoot, gwNoForm, false);
      try {
        const resp = await clientNoForm.prompt("run remote");
        expect(resp.error).toBeUndefined();
        expect(clientNoForm.elicitationParams.length).toBe(0);
        const toolOut = toolResultTextFromRequest(gwNoForm.requests[1]!.body, "acp_no_form");
        expect(toolOut).toContain(noFormRoot.workspace);
        expect(toolOut).toContain("cannot ask here");
      } finally {
        await clientNoForm.close();
      }

      // 2) ACP client WITH form elicitation:
      //    Turn 1: No -> E8, second remote call in same turn -> E8 with no second prompt.
      //    Turn 2: asks again -> Yes -> writes config.json keeping vcpus & rules -> PR 1 refusal.
      //    Turn 3: covered -> PR 1 refusal with no prompt.
      const formRoot = createRoot(
        { vcpus: 4, rules: [{ command: "zig build*", runner: "remote" }] },
        "full-access",
      );
      const gwForm = startFakeGateway([
        // Turn 1: two remote calls
        toolCall("acp_t1_a", "shell", { action: "run", command: "zig build", runner: "remote" }),
        toolCall("acp_t1_b", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("t1-done"),
        // Turn 2: remote call (person answers Yes)
        toolCall("acp_t2", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("t2-done"),
        // Turn 3: remote call (now covered, no prompt)
        toolCall("acp_t3", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("t3-done"),
      ]);
      let elicitCount = 0;
      const clientForm = await runAcpSession(formRoot, gwForm, true, () => {
        elicitCount += 1;
        if (elicitCount === 1) return { action: "accept", content: { copy: "No" } };
        return { action: "accept", content: { copy: "Yes" } };
      });
      try {
        await clientForm.prompt("turn 1");
        expect(clientForm.elicitationParams.length).toBe(1);
        expect(String(clientForm.elicitationParams[0]!.message)).toContain(
          "Copy this repository to a sandbox on vercel?",
        );
        expect(toolResultTextFromRequest(gwForm.requests[1]!.body, "acp_t1_a")).toContain(DECLINED_TEXT);
        expect(toolResultTextFromRequest(gwForm.requests[2]!.body, "acp_t1_b")).toContain(DECLINED_TEXT);

        await clientForm.prompt("turn 2");
        expect(clientForm.elicitationParams.length).toBe(2);
        expect(toolResultTextFromRequest(gwForm.requests[4]!.body, "acp_t2")).toContain(REMOTE_NOT_IN_BUILD);

        const saved = JSON.parse(readFileSync(join(formRoot.fxHome, "sandbox", "config.json"), "utf8"));
        expect(saved.vcpus).toBe(4);
        expect(saved.rules).toEqual([{ command: "zig build*", runner: "remote" }]);
        expect(saved.copy).toEqual([formRoot.workspace]);

        await clientForm.prompt("turn 3");
        expect(clientForm.elicitationParams.length).toBe(2);
        expect(toolResultTextFromRequest(gwForm.requests[6]!.body, "acp_t3")).toContain(REMOTE_NOT_IN_BUILD);
      } finally {
        await clientForm.close();
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI (tmux): full-access asks Yes/No; No declines for the turn; next turn Yes writes copy and keeps other keys",
    async () => {
      const root = createRoot(
        { vcpus: 2, rules: [{ command: "zig build*", runner: "remote" }] },
        "full-access",
      );
      const gw = startFakeGateway([
        // Turn 1: two remote calls -> first gets No (E8), second gets E8 with no prompt
        toolCall("tui_t1_a", "shell", { action: "run", command: "zig build", runner: "remote" }),
        toolCall("tui_t1_b", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("TUI_TURN1_DONE"),
        // Turn 2: remote call -> asks again -> Yes writes config.json -> PR 1 refusal
        toolCall("tui_t2", "shell", { action: "run", command: "zig build", runner: "remote" }),
        finalText("TUI_TURN2_DONE"),
      ]);
      const stderrPath = join(root.root, "tui-stderr.log");
      writeFileSync(stderrPath, "");
      activeSession = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: gatewayEnv(root, gw, { FX_PERMISSION_MODE: "full-access" }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);

      // Turn 1: send prompt, see Yes/No copy prompt, press 2 (No) + Enter.
      await activeSession.sendText("run remote build 1");
      await activeSession.waitForText("Copy this repository to a sandbox on vercel?", TIMEOUT);
      const promptGrid = await activeSession.capturePane();
      expect(promptGrid).toContain("1. Yes");
      expect(promptGrid).toContain("2. No");
      await activeSession.sendKeys("2");
      await activeSession.sendKeys("Enter");
      await activeSession.waitForReplyAndTurnEnd("TUI_TURN1_DONE", TIMEOUT);

      expect(toolResultTextFromRequest(gw.requests[1]!.body, "tui_t1_a")).toContain(DECLINED_TEXT);
      expect(toolResultTextFromRequest(gw.requests[2]!.body, "tui_t1_b")).toContain(DECLINED_TEXT);
      const afterNo = JSON.parse(readFileSync(join(root.fxHome, "sandbox", "config.json"), "utf8"));
      expect(afterNo.copy).toBeUndefined();

      // Turn 2: send next message -> decline cleared -> prompt appears again -> press 1 (Yes) + Enter.
      await activeSession.sendText("run remote build 2");
      await activeSession.waitForText("Copy this repository to a sandbox on vercel?", TIMEOUT);
      await activeSession.sendKeys("1");
      await activeSession.sendKeys("Enter");
      await activeSession.waitForReplyAndTurnEnd("TUI_TURN2_DONE", TIMEOUT);

      expect(toolResultTextFromRequest(gw.requests[4]!.body, "tui_t2")).toContain(REMOTE_NOT_IN_BUILD);
      const afterYes = JSON.parse(readFileSync(join(root.fxHome, "sandbox", "config.json"), "utf8"));
      expect(afterYes.vcpus).toBe(2);
      expect(afterYes.rules).toEqual([{ command: "zig build*", runner: "remote" }]);
      expect(afterYes.copy).toEqual([root.workspace]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI (tmux): monitor follows placement rules (unmatched runs locally; remote-rule asks copy consent then PR 1 refusal)",
    async () => {
      const root = createRoot(
        { rules: [{ command: "zig build*", runner: "remote" }] },
        "full-access",
      );
      writeFileSync(
        join(root.fxHome, "settings.json"),
        JSON.stringify({
          permission_mode: "full-access",
          experimental: { sandbox_execution: true, monitor: true },
        }),
      );
      const gw = startFakeGateway([
        // Unmatched monitor runs locally with no copy prompt.
        toolCall("mon_local", "monitor", {
          action: "start",
          command: "echo MON_LOCAL_OK",
          description: "local check",
        }),
        // Remote-rule monitor triggers copy consent; Yes writes copy then hits PR 1 refusal.
        toolCall("mon_remote", "monitor", {
          action: "start",
          command: "zig build test",
          description: "remote build check",
        }),
        finalText("MON_TURN_DONE"),
      ]);
      const stderrPath = join(root.root, "tui-monitor-stderr.log");
      writeFileSync(stderrPath, "");
      activeSession = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: gatewayEnv(root, gw, { FX_PERMISSION_MODE: "full-access" }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);

      await activeSession.sendText("start monitors");
      await activeSession.waitForText("Copy this repository to a sandbox on vercel?", TIMEOUT);
      // Local monitor already ran and returned before the remote monitor asked.
      const localOut = toolResultTextFromRequest(gw.requests[1]!.body, "mon_local");
      expect(localOut).toContain("MON_LOCAL_OK");
      expect(localOut).not.toContain("remote runs are not in this build yet.");
      expect(localOut).not.toContain("cannot ask here");

      await activeSession.sendKeys("1");
      await activeSession.sendKeys("Enter");
      await activeSession.waitForReplyAndTurnEnd("MON_TURN_DONE", TIMEOUT);

      const remoteOut = toolResultTextFromRequest(gw.requests[2]!.body, "mon_remote");
      expect(remoteOut).toContain(REMOTE_NOT_IN_BUILD);
      const saved = JSON.parse(readFileSync(join(root.fxHome, "sandbox", "config.json"), "utf8"));
      expect(saved.copy).toEqual([root.workspace]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );
});
