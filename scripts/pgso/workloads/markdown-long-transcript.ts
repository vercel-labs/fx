import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "../../../tests/e2e/tmux-helpers";
import {
  assert,
  assertEqual,
  assertIncludes,
  recordTuiExit,
  recordTuiPane,
  runWorkload,
  tmuxFxCommand,
  workloadEnv,
} from "./lib/harness";

function countUserTurns(body: string): number {
  const prompt = JSON.parse(body).prompt as Array<{ role?: string }>;
  return prompt.filter((m) => m.role === "user").length;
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

function richMarkdownTurn(turn: number, finalMarker: string): string {
  const rows = Array.from(
    { length: 65 },
    (_, i) =>
      `| item_${turn}_${i} | \`src/ui/render_engine/module_${i % 9}.zig\` | https://example.com/docs/run/${turn}/${i}?ref=trace | ${i * 13} ms | ok |`,
  ).join("\n");
  const bullets = Array.from(
    { length: 55 },
    (_, i) =>
      `- **Step ${turn}.${i}**: verified soft wrapping and ANSI width measurement across long prose tokens alpha_${turn}_${i}_beta_${i}_gamma_${i}_delta_${i} with inline \`fn wrapAssistantTextFromRow(row: usize, cols: usize)\` and link https://example.org/spec/item-${turn}-${i} plus safe reference key=demo_public_placeholder_${i}.`,
  ).join("\n");
  const paragraphs = Array.from(
    { length: 16 },
    (_, i) =>
      `Paragraph ${turn}.${i}: The terminal renderer projects structured transcript blocks into wrapped logical rows, validates frame surfaces, compares cell equality across wide glyphs and SGR attributes, and emits minimal terminal diffs while scanning output streams for credential URLs like https://demo.example.net/path/${turn}/${i} without dropping user state.`,
  ).join("\n\n");
  return [
    `# Section ${turn}: EARLY_HEADING_T${turn}`,
    "",
    paragraphs,
    "",
    "```zig",
    `pub fn computeTurn${turn}(input: usize) usize {`,
    "    var total: usize = 0;",
    "    for (0..input) |idx| {",
    "        total += (idx * 3) ^ (idx >> 1);",
    "    }",
    "    return total;",
    "}",
    "```",
    "",
    "| Item | File | URL | Cost | Status |",
    "| --- | --- | --- | --- | --- |",
    rows,
    "",
    bullets,
    "",
    `Completed ${finalMarker}.`,
  ].join("\n");
}

await runWorkload("markdown-long-transcript", async (ctx) => {
  assert(tmuxAvailable(), "tmux is required for markdown-long-transcript workload");
  const root = ctx.createRoot("markdown", { sandbox: "none", permission_mode: "auto" });
  const sampleFile = join(root.workspace, "sample.ts");
  writeFileSync(sampleFile, "export const version = 1;\nexport const label = \"before\";\n");

  const ansiScript = join(root.workspace, "emit-ansi.sh");
  writeFileSync(
    ansiScript,
    [
      "#!/bin/sh",
      "i=0",
      "while [ $i -lt 320 ]; do",
      '  printf "\\033[36m[row %03d]\\033[0m \\033[1mmodule_%02d.zig\\033[0m https://example.com/logs/%03d long_wrapped_payload_token_alpha_beta_gamma_delta_epsilon_%03d\\n" "$i" "$((i % 16))" "$i" "$i"',
      "  i=$((i + 1))",
      "done",
      "cat sample.ts",
    ].join("\n") + "\n",
  );

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway((body) => {
      const turns = countUserTurns(body);
      const tools = countToolResults(body);
      if (turns === 1) {
        return fakeGatewayFinalText(richMarkdownTurn(1, "MD_TURN_1_OK"));
      }
      if (turns === 2) {
        if (tools === 0) {
          return fakeGatewayToolCall("md_read", "read_file", { path: "sample.ts" });
        }
        if (tools === 1) {
          return fakeGatewayToolCall("md_edit", "edit_file", {
            path: "sample.ts",
            old_string: "export const label = \"before\";",
            new_string: "export const label = \"after\";",
          });
        }
        if (tools === 2) {
          return fakeGatewayToolCall("md_sh", "shell", {
            action: "run",
            command: "sh emit-ansi.sh",
          });
        }
        return fakeGatewayFinalText(richMarkdownTurn(2, "MD_TURN_2_OK"));
      }
      if (turns === 3) {
        return fakeGatewayFinalText(richMarkdownTurn(3, "MD_TURN_3_OK"));
      }
      return fakeGatewayFinalText(richMarkdownTurn(4, "MD_RESUME_TURN_4_OK"));
    }),
  );

  const env = workloadEnv(root.home, gateway, { FX_PERMISSION_MODE: "auto" });

  const session = await TmuxSession.create({
    cmd: tmuxFxCommand(ctx.bin),
    cwd: root.workspace,
    width: 120,
    height: 36,
    env,
  });
  ctx.defer("kill(tmux)", () => session.kill());

  await session.waitForComposer(20_000);

  await session.sendText("Render markdown turn one.");
  await session.waitForReplyAndTurnEnd("MD_TURN_1_OK", 30_000);

  await session.sendText("Read, edit, and run ANSI tool output report.");
  await session.waitForReplyAndTurnEnd("MD_TURN_2_OK", 30_000);

  await session.sendText("Render markdown turn three.");
  await session.waitForReplyAndTurnEnd("MD_TURN_3_OK", 30_000);

  // Open full transcript alternate screen with Ctrl+O, scroll up and back down through the
  // projected transcript, then close and wait for the inline composer to return.
  const FULL_FOOTER = "esc close · pgup/pgdn scroll";
  await session.sendKeys("C-o");
  await session.waitForText(FULL_FOOTER, 15_000);
  for (let page = 0; page < 6; page++) {
    const before = await session.capturePane();
    await session.sendKeys("PPage");
    await session.waitForPane((pane) => pane !== before && pane.includes(FULL_FOOTER), 15_000);
  }
  for (let page = 0; page < 4; page++) {
    const before = await session.capturePane();
    await session.sendKeys("NPage");
    await session.waitForPane((pane) => pane !== before && pane.includes(FULL_FOOTER), 15_000);
  }
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !pane.includes(FULL_FOOTER), 15_000);
  await session.waitForComposer(15_000);

  assertIncludes(readFileSync(sampleFile, "utf8"), "export const label = \"after\";", "sample.ts edited");

  await session.sendText("/quit");
  assert(await session.waitForSessionEnd(15_000), "TUI session did not exit after /quit");
  recordTuiExit("markdown-primary", session.recordedExitStatus());
  assertEqual(session.recordedExitStatus(), 0, "TUI exit status after /quit");

  // Resume the saved multi-turn session in a fresh TUI to exercise resume transcript projection.
  const resumed = await TmuxSession.create({
    cmd: tmuxFxCommand(ctx.bin, ["--resume", "last"]),
    cwd: root.workspace,
    width: 100,
    height: 32,
    env,
  });
  ctx.defer("kill(tmux-resumed)", () => resumed.kill());

  await resumed.waitForComposer(20_000);
  await resumed.waitForText("MD_TURN_3_OK", 20_000);
  await resumed.sendText("Continue resumed markdown session.");
  await resumed.waitForReplyAndTurnEnd("MD_RESUME_TURN_4_OK", 30_000);
  await recordTuiPane("markdown-long-transcript", "after-resume-turn-4", resumed);
  await resumed.sendText("/quit");
  assert(await resumed.waitForSessionEnd(15_000), "Resumed TUI session did not exit after /quit");
  recordTuiExit("markdown-resumed", resumed.recordedExitStatus());
  assertEqual(resumed.recordedExitStatus(), 0, "Resumed TUI exit status after /quit");
});
