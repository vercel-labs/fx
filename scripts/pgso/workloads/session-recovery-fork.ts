import { appendFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { sessionDir } from "../../../tests/e2e/saved-sessions";
import { fakeGatewayFinalText, fakeGatewayToolCall, startDynamicFakeGateway } from "../../../tests/e2e/tmux-helpers";
import { AcpClient } from "./lib/acp-client";
import { assert, assertEqual, assertIncludes, runFxWorkload, runWorkload, workloadEnv } from "./lib/harness";

await runWorkload("session-recovery-fork", async (ctx) => {
  const root = ctx.createRoot("session-recovery-fork");

  let step = 0;
  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway((body) => {
      step += 1;
      if (body.includes("unknown_tool_probe")) {
        if (!body.includes("missing_pgso_tool")) {
          return fakeGatewayToolCall("call_missing_1", "missing_pgso_tool", { value: 1 });
        }
        return fakeGatewayFinalText("UNKNOWN_TOOL_HANDLED_OK");
      }
      if (step === 1) return fakeGatewayFinalText("INITIAL_SESSION_TURN_OK");
      return fakeGatewayFinalText(`FOLLOWUP_TURN_${step}_OK`);
    }),
  );

  const env = workloadEnv(root.home, gateway);

  // 1. Create a v2 session via fx ask.
  const first = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "Start baseline session for fork and recovery."],
    { cwd: root.workspace, env, timeoutMs: 30_000 },
  );
  assertEqual(first.code, 0, `first ask exit (stderr: ${first.stderr})`);
  const firstJson = JSON.parse(first.stdout.trim()) as { session_id: string; output: string };
  const sessionId = firstJson.session_id;
  assert(sessionId.length > 0, "expected session_id");
  assertIncludes(firstJson.output, "INITIAL_SESSION_TURN_OK", "first turn output");

  const logPath = join(sessionDir(root.home, sessionId), "log.jsonl");
  assert(existsSync(logPath), `expected session log at ${logPath}`);

  // 2. Fork the saved session via CLI (`fx session fork <id> --json`).
  const forked = await runFxWorkload(ctx.bin, ["session", "fork", sessionId, "--json"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assertEqual(forked.code, 0, `session fork exit (stderr: ${forked.stderr})`);
  const forkJson = JSON.parse(forked.stdout.trim()) as { fork_id?: string; id?: string; session_id?: string };
  const forkedId = forkJson.fork_id ?? forkJson.id ?? forkJson.session_id ?? "";
  assert(forkedId.length > 0 && forkedId !== sessionId, "fork produced distinct session id");

  // 3. Append a truncated/corrupt JSONL line and recover via `fx session recover <id>`.
  appendFileSync(logPath, '{"kind":"turn","partial_truncated_json":');
  const recovered = await runFxWorkload(ctx.bin, ["session", "recover", sessionId, "--json"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assertEqual(recovered.code, 0, `session recover exit (stderr: ${recovered.stderr})`);

  // 4. Resume the recovered session and verify it continues cleanly.
  const resumed = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "--resume", sessionId, "Continue after session recovery."],
    { cwd: root.workspace, env, timeoutMs: 30_000 },
  );
  assertEqual(resumed.code, 0, `resumed ask exit (stderr: ${resumed.stderr})`);
  assertIncludes(resumed.stdout, "FOLLOWUP_TURN_", "resumed turn reply");

  // 5. ACP unknown-tool error handling + session/cancel path.
  const acp = AcpClient.start({ bin: ctx.bin, cwd: root.workspace, env });
  try {
    await acp.request("initialize", { protocolVersion: 1 });
    const created = (await acp.request("session/new", { cwd: root.workspace, mcpServers: [] })) as {
      sessionId: string;
    };
    const mark = acp.messages.length;
    const unknownToolPrompt = (await acp.request("session/prompt", {
      sessionId: created.sessionId,
      prompt: [{ type: "text", text: "Run unknown_tool_probe now." }],
    })) as { stopReason: string };
    assertEqual(unknownToolPrompt.stopReason, "end_turn", "ACP unknown tool finishes end_turn");
    assertIncludes(acp.agentText(mark), "UNKNOWN_TOOL_HANDLED_OK", "ACP unknown tool handled");
    // Exercise session/cancel notification path (idempotent when idle).
    acp.notify("session/cancel", { sessionId: created.sessionId });
    const afterCancel = (await acp.request("session/prompt", {
      sessionId: created.sessionId,
      prompt: [{ type: "text", text: "Confirm session usable after cancel." }],
    })) as { stopReason: string };
    assertEqual(afterCancel.stopReason, "end_turn", "ACP post-cancel prompt finishes");
  } finally {
    await acp.close();
  }
});
