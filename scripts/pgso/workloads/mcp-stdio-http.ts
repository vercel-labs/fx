import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { startModernMcpHttpFixture } from "../../../tests/e2e/fixtures/mcp-modern-http";
import { waitForCondition } from "../../../tests/e2e/fixtures/shared-helpers";
import { processAlive } from "../../../tests/e2e/process-alive";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "../../../tests/e2e/tmux-helpers";
import {
  assert,
  assertEqual,
  assertIncludes,
  runFxWorkload,
  runWorkload,
  workloadEnv,
} from "./lib/harness";

const STDIO_FIXTURE = resolve(
  import.meta.dirname,
  "../../../tests/e2e/fixtures/mcp-modern-stdio.mjs",
);

function toolResultText(body: string, callId: string): string {
  const prompt = JSON.parse(body).prompt as Array<{ role?: string; content?: unknown }>;
  for (const message of prompt) {
    if (message.role !== "tool" || !Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.toolCallId === callId) return JSON.stringify(part);
    }
  }
  return "";
}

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

await runWorkload("mcp-stdio-http", async (ctx) => {
  const root = ctx.createRoot("mcp");
  const wireLogPath = join(root.root, "stdio-wire.jsonl");
  const pidPath = join(root.root, "stdio.pid");

  // Install a local skill so toolbox open(skill) is exercised alongside MCP servers.
  const skillDir = join(root.home, ".fx", "skills", "pgso-check");
  mkdirSync(skillDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(skillDir, "SKILL.md"),
    "---\nname: pgso-check\ndescription: Synthetic skill for PGSO toolbox training.\n---\nPGSO_SKILL_INSTRUCTIONS_OK\n",
  );

  // Start two local HTTP MCP fixtures: JSON response mode and SSE response mode.
  const httpJson = startModernMcpHttpFixture("json");
  ctx.defer("stop(httpJson)", () => httpJson.stop());
  const httpSse = startModernMcpHttpFixture("sse");
  ctx.defer("stop(httpSse)", () => httpSse.stop());

  // Configure stdio MCP server in ~/.fx/mcp.json, and add the HTTP servers via `fx mcp add`.
  writeFileSync(
    join(root.home, ".fx", "mcp.json"),
    JSON.stringify(
      {
        mcpServers: {
          localstdio: {
            command: process.execPath,
            args: [STDIO_FIXTURE],
            env: {
              FX_MCP_WIRE_LOG: wireLogPath,
              FX_MCP_PID_PATH: pidPath,
              FX_MCP_RESULT_TEXT: "STDIO_MCP_PAYLOAD_OK",
            },
          },
        },
      },
      null,
      2,
    ) + "\n",
    { mode: 0o600 },
  );

  const cliEnv = workloadEnv(root.home);
  const addJson = await runFxWorkload(ctx.bin, ["mcp", "add", "--no-login", "httpjson", httpJson.url], {
    cwd: root.workspace,
    env: cliEnv,
    timeoutMs: 30_000,
  });
  assertEqual(addJson.code, 0, `mcp add httpjson exit (stderr: ${addJson.stderr})`);

  const addSse = await runFxWorkload(ctx.bin, ["mcp", "add", "--no-login", "httpsse", httpSse.url], {
    cwd: root.workspace,
    env: cliEnv,
    timeoutMs: 30_000,
  });
  assertEqual(addSse.code, 0, `mcp add httpsse exit (stderr: ${addSse.stderr})`);

  const listOut = await runFxWorkload(ctx.bin, ["mcp", "list", "--json"], {
    cwd: root.workspace,
    env: cliEnv,
    timeoutMs: 30_000,
  });
  assertEqual(listOut.code, 0, `mcp list --json exit (stderr: ${listOut.stderr})`);
  assertIncludes(listOut.stdout, "localstdio", "mcp list includes stdio server");
  assertIncludes(listOut.stdout, "httpjson", "mcp list includes httpjson server");
  assertIncludes(listOut.stdout, "httpsse", "mcp list includes httpsse server");

  let skillResult = "";
  let stdioResult = "";
  let httpJsonResult = "";
  let httpSseResult = "";

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway((body) => {
      const n = toolResultCount(body);
      if (n === 0) {
        return fakeGatewayToolCall("open_skill", "toolbox", { open: "pgso-check" });
      }
      if (n === 1) {
        skillResult = toolResultText(body, "open_skill");
        return fakeGatewayToolCall("search_stdio", "toolbox", { search: "", server: "localstdio" });
      }
      if (n === 2) {
        return fakeGatewayToolCall("run_stdio", "toolbox", {
          run: "mcp_localstdio_echo",
          arguments: { text: "ping-stdio" },
        });
      }
      if (n === 3) {
        stdioResult = toolResultText(body, "run_stdio");
        return fakeGatewayToolCall("open_httpjson", "toolbox", { open: "httpjson" });
      }
      if (n === 4) {
        return fakeGatewayToolCall("run_httpjson", "toolbox", {
          run: "mcp_httpjson_echo",
          arguments: { text: "ping-http-json" },
        });
      }
      if (n === 5) {
        httpJsonResult = toolResultText(body, "run_httpjson");
        return fakeGatewayToolCall("open_httpsse", "toolbox", { open: "httpsse" });
      }
      if (n === 6) {
        return fakeGatewayToolCall("run_httpsse", "toolbox", {
          run: "mcp_httpsse_echo",
          arguments: { text: "ping-http-sse" },
        });
      }
      httpSseResult = toolResultText(body, "run_httpsse");
      return fakeGatewayFinalText("MCP_STDIO_HTTP_OK");
    }),
  );

  const askEnv = workloadEnv(root.home, gateway);
  const run = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "--no-save", "Open the skill and dispatch stdio and HTTP MCP tools."],
    { cwd: root.workspace, env: askEnv, timeoutMs: 45_000 },
  );
  assertEqual(run.code, 0, `mcp ask exit (stderr: ${run.stderr})`);

  const parsed = JSON.parse(run.stdout.trim()) as { output: string };
  assertIncludes(parsed.output, "MCP_STDIO_HTTP_OK", "final output");
  assertIncludes(skillResult, "PGSO_SKILL_INSTRUCTIONS_OK", "skill opened via toolbox");
  assertIncludes(stdioResult, "STDIO_MCP_PAYLOAD_OK", "stdio MCP tool result");
  assertIncludes(httpJsonResult, "MODERN_HTTP_TOOL_RESULT", "HTTP JSON MCP tool result");
  assertIncludes(httpSseResult, "MODERN_HTTP_TOOL_RESULT", "HTTP SSE MCP tool result");

  assert(existsSync(wireLogPath), "expected stdio MCP wire log");
  assertIncludes(readFileSync(wireLogPath, "utf8"), "\"tools/call\"", "stdio wire log tools/call");
  assert(
    httpJson.requests.some((req) => req.message.method === "tools/call"),
    "httpjson server saw tools/call",
  );
  assert(
    httpSse.requests.some((req) => req.message.method === "tools/call"),
    "httpsse server saw tools/call",
  );

  // Wait for stdio MCP child to exit cleanly after fx ends.
  if (existsSync(pidPath)) {
    const pid = Number(readFileSync(pidPath, "utf8").trim());
    if (Number.isInteger(pid) && pid > 0) {
      await waitForCondition(() => !processAlive(pid), 10_000);
    }
  }
});
