import { chmodSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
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

function countToolResults(body: string): number {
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

await runWorkload("streaming-tools", async (ctx) => {
  const root = ctx.createRoot("streaming", { sandbox: "none" });
  const scriptPath = join(root.workspace, "emit-report.sh");
  writeFileSync(
    scriptPath,
    [
      "#!/bin/sh",
      "printf 'REPORT_HEAD\\n'",
      "i=0",
      "while [ \"$i\" -lt 1600 ]; do",
      "  printf 'line_%04d: deterministic_payload_alpha_beta_gamma_delta_0123456789\\n' \"$i\"",
      "  i=$((i + 1))",
      "done",
      "printf 'REPORT_TAIL_TOKEN=PGSO_STREAM_OK\\n'",
    ].join("\n") + "\n",
  );
  chmodSync(scriptPath, 0o755);
  writeFileSync(join(root.workspace, ".fx.json"), JSON.stringify({ response_style: "concise" }) + "\n");

  let observedTail = "";
  let mode: "json" | "text" = "json";

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway((body) => {
      const results = countToolResults(body);
      if (mode === "json") {
        if (results === 0) {
          return fakeGatewaySse([
            { type: "reasoning-start", id: "r1" },
            { type: "reasoning-delta", id: "r1", delta: "Planning shell inspection and verification." },
            { type: "reasoning-end", id: "r1" },
            { type: "text-delta", id: "t1", delta: "Running the local report script now.\n" },
            {
              type: "tool-call",
              toolCallId: "sh_big",
              toolName: "shell",
              input: { action: "run", command: "sh ./emit-report.sh" },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
              usage: { inputTokens: { total: 42 }, outputTokens: { total: 18 } },
            },
          ]);
        }
        if (results === 1) {
          const first = toolResultText(body, "sh_big");
          const handleMatch = /<tool_result_handle>([^<]+)<\/tool_result_handle>/.exec(first);
          if (handleMatch?.[1]) {
            return fakeGatewayToolCall("read_big", "read_tool_result", {
              handle: handleMatch[1],
              query: "REPORT_TAIL_TOKEN",
            });
          }
          return fakeGatewayToolCall("sh_marker", "shell", {
            action: "run",
            command: "printf 'PGSO_STREAM_OK' > stream-marker.txt && cat stream-marker.txt",
          });
        }
        if (results === 2) {
          observedTail = toolResultText(body, "read_big") || toolResultText(body, "sh_marker");
          return fakeGatewayToolCall("sh_write_marker", "shell", {
            action: "run",
            command: "printf 'PGSO_STREAM_OK' > stream-marker.txt",
          });
        }
        return fakeGatewaySse([
          { type: "text-delta", id: "t2", delta: "Stream and tool turn finished: " },
          { type: "text-delta", id: "t2", delta: "STREAMING_TOOLS_JSON_OK" },
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: { inputTokens: { total: 96 }, outputTokens: { total: 24 } },
          },
        ]);
      }

      if (results === 0) {
        return fakeGatewayToolCall("sh_text", "shell", {
          action: "run",
          command: "printf 'TEXT_MODE_PROBE_OK\\n'",
        });
      }
      return fakeGatewayFinalText(
        [
          "# Summary",
          "",
          "Completed **streaming** check with inline `shell` execution.",
          "",
          "```ts",
          "export const status = \"STREAMING_TOOLS_TEXT_OK\";",
          "```",
        ].join("\n"),
      );
    }),
  );

  const env = workloadEnv(root.home, gateway);

  const jsonRun = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "Run emit-report.sh and verify the tail marker."],
    { cwd: root.workspace, env, timeoutMs: 45_000 },
  );
  assertEqual(jsonRun.code, 0, `json ask exit (stderr: ${jsonRun.stderr})`);
  const parsed = JSON.parse(jsonRun.stdout.trim()) as {
    output: string;
    steps: number;
    session_id: string;
    tool_calls: Array<{ name: string; status: string }>;
  };
  assertIncludes(parsed.output, "STREAMING_TOOLS_JSON_OK", "json ask output");
  assert(parsed.steps >= 3, `expected >= 3 steps, got ${parsed.steps}`);
  assert(parsed.session_id.length > 0, "expected non-empty session_id");
  const toolNames = parsed.tool_calls.map((call) => call.name);
  assert(toolNames.includes("shell"), `expected shell tool call, got ${JSON.stringify(toolNames)}`);
  assert(
    parsed.tool_calls.every((call) => call.status === "success"),
    `expected all tool calls to succeed, got ${JSON.stringify(parsed.tool_calls)}`,
  );
  assertIncludes(observedTail, "PGSO_STREAM_OK", "observed tail token");
  assertEqual(
    readFileSync(join(root.workspace, "stream-marker.txt"), "utf8"),
    "PGSO_STREAM_OK",
    "stream-marker.txt written by shell tool",
  );

  mode = "text";
  const textRun = await runFxWorkload(
    ctx.bin,
    ["ask", "--auto", "--no-save", "Summarize the check in markdown."],
    { cwd: root.workspace, env, timeoutMs: 45_000 },
  );
  assertEqual(textRun.code, 0, `text ask exit (stderr: ${textRun.stderr})`);
  assertIncludes(textRun.stdout, "STREAMING_TOOLS_TEXT_OK", "text ask markdown output");
  assert(gateway.requests.length >= 6, `expected >= 6 gateway requests, got ${gateway.requests.length}`);
});
