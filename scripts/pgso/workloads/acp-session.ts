import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { waitForCondition } from "../../../tests/e2e/fixtures/shared-helpers";
import { processAlive } from "../../../tests/e2e/process-alive";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "../../../tests/e2e/tmux-helpers";
import { AcpClient } from "./lib/acp-client";
import { assert, assertEqual, assertIncludes, runWorkload, workloadEnv } from "./lib/harness";

const STDIO_FIXTURE = resolve(
  import.meta.dirname,
  "../../../tests/e2e/fixtures/mcp-modern-stdio.mjs",
);

function toolResultCount(body: string): number {
  const prompt = JSON.parse(body).prompt as Array<{ role?: string; content?: unknown }>;
  let count = 0;
  for (const message of prompt) {
    if (message.role !== "tool" || !Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result") count += 1;
    }
  }
  return count;
}

await runWorkload("acp-session", async (ctx) => {
  const root = ctx.createRoot("acp", { permission_mode: "ask" });
  const pidPath = join(root.root, "acp-mcp.pid");
  const targetFile = join(root.workspace, "acp-output.txt");

  let phase: "first" | "resumed" = "first";
  let mcpToolSeen = false;

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway((body) => {
      const n = toolResultCount(body);
      if (phase === "first") {
        if (n === 0) {
          return fakeGatewayToolCall("acp_write", "write_file", {
            path: "acp-output.txt",
            content: "ACP_WRITTEN_CONTENT_OK\n",
          });
        }
        if (n === 1) {
          return fakeGatewayToolCall("acp_mcp_open", "toolbox", { open: "fixture" });
        }
        if (n === 2) {
          return fakeGatewayToolCall("acp_mcp_call", "toolbox", {
            run: "mcp_fixture_echo",
            arguments: { text: "acp-hello" },
          });
        }
        if (body.includes("ACP_MCP_RESULT_OK")) mcpToolSeen = true;
        return fakeGatewayFinalText("ACP_TURN_ONE_OK");
      }
      return fakeGatewayFinalText("ACP_RESUMED_TURN_OK");
    }),
  );

  const env = workloadEnv(root.home, gateway);
  const mcpServer = {
    name: "fixture",
    command: process.execPath,
    args: [STDIO_FIXTURE],
    env: [
      { name: "FX_MCP_RESULT_TEXT", value: "ACP_MCP_RESULT_OK" },
      { name: "FX_MCP_PID_PATH", value: pidPath },
    ],
  };

  // 1. Start first `fx acp`, initialize, create session with MCP server, run prompt with permission approval.
  const first = AcpClient.start({ bin: ctx.bin, cwd: root.workspace, env });
  ctx.defer("close(acp-first)", () => first.close());

  const init = await first.request("initialize", {
    protocolVersion: 1,
    clientCapabilities: {},
  });
  assert(init && typeof init === "object", "initialize must return result object");

  const created = await first.request("session/new", {
    cwd: root.workspace,
    mcpServers: [mcpServer],
  });
  const sessionId = created?.sessionId as string;
  assert(typeof sessionId === "string" && sessionId.length > 0, "session/new must return sessionId");

  const prompt1 = await first.request("session/prompt", {
    sessionId,
    prompt: [{ type: "text", text: "Write acp-output.txt and invoke the fixture MCP tool." }],
  });
  assertEqual(prompt1?.stopReason, "end_turn", "first prompt stopReason");
  assertIncludes(first.agentText(), "ACP_TURN_ONE_OK", "first ACP agent message");
  assert(first.permissionRequests.length >= 1, "expected ACP permission request for write_file");
  assert(existsSync(targetFile), "expected write_file to create acp-output.txt");
  assertEqual(readFileSync(targetFile, "utf8"), "ACP_WRITTEN_CONTENT_OK\n", "acp-output.txt content");
  assert(mcpToolSeen, "expected ACP MCP tool result in follow-up gateway request");

  const firstExit = await first.close();
  assertEqual(firstExit, 0, `first fx acp exit (stderr: ${first.stderr})`);

  if (existsSync(pidPath)) {
    const pid = Number(readFileSync(pidPath, "utf8").trim());
    if (Number.isInteger(pid) && pid > 0) {
      await waitForCondition(() => !processAlive(pid), 10_000);
    }
  }

  // 2. Start second `fx acp`, load the saved session via `session/load`, and run a follow-up prompt.
  phase = "resumed";
  const second = AcpClient.start({ bin: ctx.bin, cwd: root.workspace, env });
  ctx.defer("close(acp-second)", () => second.close());

  await second.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await second.request("session/load", {
    sessionId,
    cwd: root.workspace,
    mcpServers: [],
  });

  const beforeTurn2 = second.messages.length;
  const prompt2 = await second.request("session/prompt", {
    sessionId,
    prompt: [{ type: "text", text: "Confirm resumed session." }],
  });
  assertEqual(prompt2?.stopReason, "end_turn", "resumed prompt stopReason");
  assertIncludes(second.agentText(beforeTurn2), "ACP_RESUMED_TURN_OK", "resumed ACP agent message");

  const secondExit = await second.close();
  assertEqual(secondExit, 0, `second fx acp exit (stderr: ${second.stderr})`);
});
