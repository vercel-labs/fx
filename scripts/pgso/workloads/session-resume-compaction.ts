import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { endedLogLines, sessionDir } from "../../../tests/e2e/saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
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

const MODEL = "fixture/pgso-compaction";

function finalTextWithoutUsage(text: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

await runWorkload("session-resume-compaction", async (ctx) => {
  const root = ctx.createRoot("session-compaction", { model: MODEL });

  const largeAssistant =
    "VERIFIED_ANCHOR=73\n" +
    Array.from(
      { length: 14_000 },
      (_, n) => `Reference row ${n}: bucket ${n % 17}, synthetic historical payload for compaction training.\n`,
    ).join("") +
    "PENDING_ITEM=resume-checkpoint-verify\n";

  let phase: "seed" | "resume" | "followup" = "seed";
  let titleRequests = 0;

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway(
      (body) => {
        const request = JSON.parse(body);
        if (request.tools?.length === 0 && request.toolChoice?.type === "none") {
          return fakeGatewayFinalText("Compacted turn summary");
        }
        if (phase === "seed") return finalTextWithoutUsage(largeAssistant);
        if (phase === "resume") return fakeGatewayFinalText("RESUMED_AFTER_COMPACTION_OK");
        return fakeGatewayFinalText("FOLLOWUP_TURN_OK");
      },
      {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"], context_window: 128_000, max_tokens: 8_192 }],
        titleResponses: [
          () => {
            titleRequests += 1;
            return fakeGatewayFinalText("PGSO Compaction Session");
          },
        ],
      },
    ),
  );

  const env = workloadEnv(root.home, gateway, { FX_MODEL: MODEL });

  // 1. Seed a large saved turn (triggers title generation and creates a v2 session log).
  const seed = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "Record the baseline reference table and pending checkpoint."],
    { cwd: root.workspace, env, timeoutMs: 45_000 },
  );
  assertEqual(seed.code, 0, `seed ask exit (stderr: ${seed.stderr})`);
  const seedJson = JSON.parse(seed.stdout.trim()) as { session_id: string; output: string };
  const sessionId = seedJson.session_id;
  assert(sessionId.length > 0, "expected non-empty session_id");
  assertIncludes(seedJson.output, "VERIFIED_ANCHOR=73", "seed output");

  const logPath = join(sessionDir(root.home, sessionId), "log.jsonl");
  assert(existsSync(logPath), `expected session log at ${logPath}`);
  assert(readFileSync(logPath, "utf8").length > 0, "expected nonempty v2 session log");

  // 2. Verify `fx sessions --json` discovers the saved session.
  const listed = await runFxWorkload(ctx.bin, ["sessions", "--json"], {
    cwd: root.workspace,
    env,
    timeoutMs: 30_000,
  });
  assertEqual(listed.code, 0, `sessions --json exit (stderr: ${listed.stderr})`);
  assertIncludes(listed.stdout, sessionId, "sessions --json includes created session");

  // 3. Resume the session; the large prior reply triggers automatic compaction before the model request.
  phase = "resume";
  const resumed = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "--resume", sessionId, "Continue after compaction and confirm status."],
    { cwd: root.workspace, env, timeoutMs: 45_000 },
  );
  assertEqual(resumed.code, 0, `resume ask exit (stderr: ${resumed.stderr})`);
  const resumedJson = JSON.parse(resumed.stdout.trim()) as { session_id: string; output: string };
  assertEqual(resumedJson.session_id, sessionId, "resumed session_id");
  assertIncludes(resumedJson.output, "RESUMED_AFTER_COMPACTION_OK", "resumed output");

  // 4. Send one more resumed turn to exercise loading a session with an existing compaction checkpoint.
  phase = "followup";
  const followup = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "--resume", sessionId, "Confirm follow-up after compacted replay."],
    { cwd: root.workspace, env, timeoutMs: 45_000 },
  );
  assertEqual(followup.code, 0, `followup ask exit (stderr: ${followup.stderr})`);
  const followupJson = JSON.parse(followup.stdout.trim()) as { output: string };
  assertIncludes(followupJson.output, "FOLLOWUP_TURN_OK", "followup output");

  const lines = endedLogLines(root.home, sessionId);
  const compacted = lines.filter((line) => line.kind === "compacted");
  assert(compacted.length >= 1, `expected >= 1 compacted log record, got ${compacted.length}`);
  assert(titleRequests >= 1, `expected title generation request, got ${titleRequests}`);
});
