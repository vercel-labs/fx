import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  composerContains,
  fakeGatewayFinalText,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "../../../tests/e2e/tmux-helpers";
import {
  assert,
  assertEqual,
  recordTuiExit,
  recordTuiPane,
  runWorkload,
  tmuxFxCommand,
  workloadEnv,
} from "./lib/harness";

function wrappedReply(tag: string, marker: string): string {
  const lines = Array.from(
    { length: 48 },
    (_, i) =>
      `- **${tag} row ${i}**: resize reflow verification across wrapped text segments alpha_${i}_beta_${i}_gamma_${i}_delta_${i} with \`cell_diff_${i}\` and https://example.com/resize/${tag}/${i}.`,
  ).join("\n");
  return `## ${tag} Report\n\n${lines}\n\n${marker}`;
}

await runWorkload("tui-render-resize", async (ctx) => {
  assert(tmuxAvailable(), "tmux is required for tui-render-resize workload");
  const root = ctx.createRoot("tui-resize", { permission_mode: "auto" });

  // Populate a workspace tree for @file picker path parsing and case-insensitive matching.
  for (let m = 0; m < 12; m++) {
    const dir = join(root.workspace, "src", `component_${String(m).padStart(2, "0")}`);
    mkdirSync(dir, { recursive: true });
    for (let f = 0; f < 10; f++) {
      writeFileSync(
        join(dir, `WidgetHandler_${m}_${f}.ts`),
        `export const widget_${m}_${f} = "${m}_${f}";\n`,
      );
    }
  }

  let requestIndex = 0;
  let markHeldStarted!: () => void;
  const heldStarted = new Promise<void>((resolve) => {
    markHeldStarted = resolve;
  });
  const held = heldFakeGatewayFinalText();
  ctx.defer("dispose(held)", () => held.dispose());

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway(() => {
      requestIndex += 1;
      if (requestIndex === 1) return fakeGatewayFinalText(wrappedReply("PhaseA", "TUI_FIRST_TURN_OK"));
      if (requestIndex === 2) return fakeGatewayFinalText(wrappedReply("PhaseB", "TUI_SECOND_TURN_OK"));
      if (requestIndex === 3) {
        markHeldStarted();
        held.send("HELD_STREAM_ACTIVE ");
        return held.response;
      }
      return fakeGatewayFinalText("TUI_RECOVERY_TURN_OK");
    }),
  );

  const session = await TmuxSession.create({
    cmd: tmuxFxCommand(ctx.bin),
    cwd: root.workspace,
    width: 100,
    height: 30,
    env: workloadEnv(root.home, gateway, { FX_PERMISSION_MODE: "auto" }),
  });
  ctx.defer("kill(tmux)", () => session.kill());

  await session.waitForComposer(20_000);

  // 1. Two wrapped turns so subsequent resizes reflow a real multi-screen transcript.
  const firstPrompt = "RESIZE_HISTORY_PROMPT_ONE";
  await session.sendText(firstPrompt);
  await session.waitForReplyAndTurnEnd("TUI_FIRST_TURN_OK", 30_000);

  await session.sendText("Render second wrapped turn for resize reflow.");
  await session.waitForReplyAndTurnEnd("TUI_SECOND_TURN_OK", 30_000);

  // 2. Long wrapped composer input across 6 terminal sizes (wait explicitly on content visibility).
  const tailToken = "TAIL_WRAP_VISIBLE_99";
  const longDraft =
    Array.from({ length: 16 }, (_, i) => `segment_${i}_abcdefghijklmnopqrstuvwxyz`).join(" ") +
    ` ${tailToken}`;
  await session.sendLiteralText(longDraft);
  await session.waitForText(tailToken, 15_000);

  for (const [cols, rows] of [
    [60, 18],
    [136, 40],
    [72, 22],
    [120, 36],
    [64, 20],
    [100, 30],
  ] as const) {
    await session.resizeWindow(cols, rows, 0);
    await session.waitForPane(
      (pane) => pane.includes("TAIL_WRAP") || pane.includes("VISIBLE_99"),
      15_000,
    );
  }

  await session.sendKeys("C-u");
  await session.waitForPane(hasEmptyComposer, 15_000);

  // 3. @file picker path parsing and case-insensitive match filtering.
  await session.sendLiteralText("@widgethandler_11_9");
  await session.waitForText("WidgetHandler_11_9.ts", 15_000);
  await session.sendKeys("Escape");
  await session.sendKeys("C-u");
  await session.waitForPane(hasEmptyComposer, 15_000);

  // 4. Prompt history recall with Up arrow.
  await session.sendKeys("Up");
  await session.waitForPane((pane) => composerContains(pane, "Render second wrapped turn"), 15_000);
  await session.sendKeys("C-u");
  await session.waitForPane(hasEmptyComposer, 15_000);

  // 5. Open and dismiss slash help menu.
  await session.sendText("/help");
  await session.waitForText("Commands [all]", 15_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !pane.includes("enter open"), 15_000);

  // 6. Deterministic turn cancel using a held gateway response, followed by recovery turn.
  await session.sendText("Start held turn to cancel.");
  await heldStarted;
  await session.waitForText("HELD_STREAM_ACTIVE", 15_000);
  await session.sendKeys("Escape");
  held.dispose();
  await session.waitForPane((pane) => !pane.includes("Generating"), 15_000);
  await session.waitForComposer(15_000);

  await session.sendText("Run recovery turn.");
  await session.waitForReplyAndTurnEnd("TUI_RECOVERY_TURN_OK", 30_000);
  await recordTuiPane("tui-render-resize", "after-recovery", session);

  await session.sendText("/quit");
  const ended = await session.waitForSessionEnd(15_000);
  assert(ended, "TUI session did not exit after /quit");
  recordTuiExit("tui-render-resize", session.recordedExitStatus());
  assertEqual(session.recordedExitStatus(), 0, "TUI exit status after /quit");
});
