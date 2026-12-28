import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "../../../tests/e2e/tmux-helpers";
import {
  assert,
  assertEqual,
  assertIncludes,
  recordTuiExit,
  recordTuiPane,
  runFxWorkload,
  runWorkload,
  tmuxFxCommand,
  workloadEnv,
} from "./lib/harness";

const FILE_APPROVAL_PROMPT = "Apply this change?";
const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";

await runWorkload("permissions-prompts", async (ctx) => {
  assert(tmuxAvailable(), "tmux is required for permissions-prompts workload");

  // Phase 1: Headless permission deny rule exercises permission gate + typed error feedback.
  const denyRoot = ctx.createRoot("perm-deny", {
    sandbox: "none",
    permission_mode: "ask",
    permission: { edit: "deny", write: "deny" },
  });
  const blockedFile = join(denyRoot.workspace, "blocked.txt");
  writeFileSync(blockedFile, "original-blocked\n");

  const denyGateway = ctx.trackGateway(
    "deny-gateway",
    startFakeGateway([
      fakeGatewayToolCall("deny_edit", "edit_file", {
        path: "blocked.txt",
        old_string: "original-blocked",
        new_string: "must-not-write",
      }),
      fakeGatewayFinalText("HEADLESS_DENY_HANDLED_OK"),
    ]),
  );

  const denyRun = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--no-save", "Attempt to edit blocked.txt."],
    {
      cwd: denyRoot.workspace,
      env: workloadEnv(denyRoot.home, denyGateway, { FX_PERMISSION_MODE: "ask" }),
      timeoutMs: 30_000,
    },
  );
  assertEqual(denyRun.code, 0, `headless deny exit (stderr: ${denyRun.stderr})`);
  assertIncludes(denyRun.stdout, "HEADLESS_DENY_HANDLED_OK", "headless deny output");
  assertEqual(readFileSync(blockedFile, "utf8"), "original-blocked\n", "denied file stays unchanged");

  // Phase 2: Interactive TUI `ask` mode file-approval (approve + deny) and shell approval.
  const askRoot = ctx.createRoot("perm-ask", {
    sandbox: "none",
    permission_mode: "ask",
    permission: {},
  });
  const approvedFile = join(askRoot.workspace, "approved.txt");
  const deniedFile = join(askRoot.workspace, "denied.txt");
  const shellMarker = join(askRoot.workspace, "shell-approved.txt");
  writeFileSync(approvedFile, "before-approval\n");

  const askGateway = ctx.trackGateway(
    "ask-gateway",
    startFakeGateway([
      fakeGatewayToolCall("ask_edit", "edit_file", {
        path: "approved.txt",
        old_string: "before-approval",
        new_string: "after-approval",
      }),
      fakeGatewayToolCall("ask_write_deny", "write_file", {
        path: "denied.txt",
        content: "should-not-exist\n",
      }),
      fakeGatewayToolCall("ask_shell", "shell", {
        action: "run",
        command: "printf 'SHELL_APPROVED_OK' > shell-approved.txt",
      }),
      fakeGatewayFinalText("TUI_ASK_PERMISSIONS_OK"),
    ]),
  );

  const askSession = await TmuxSession.create({
    cmd: tmuxFxCommand(ctx.bin),
    cwd: askRoot.workspace,
    width: 120,
    height: 36,
    env: workloadEnv(askRoot.home, askGateway, { FX_PERMISSION_MODE: "ask" }),
  });
  ctx.defer("kill(ask-tmux)", () => askSession.kill());

  await askSession.waitForComposer(20_000);
  await askSession.sendText("Run file and shell operations.");

  // Approve edit_file once the file-approval screen is rendered.
  await askSession.waitForAllText([FILE_APPROVAL_PROMPT, "approved.txt"], 20_000);
  await askSession.sendKeys("1");

  // Deny write_file.
  await askSession.waitForAllText([FILE_APPROVAL_PROMPT, "denied.txt"], 20_000);
  await askSession.sendKeys("3");

  // Approve shell command.
  await askSession.waitForText(COMMAND_APPROVAL_PROMPT, 20_000);
  await askSession.sendKeys("1");
  await askSession.sendKeys("Enter");

  await askSession.waitForReplyAndTurnEnd("TUI_ASK_PERMISSIONS_OK", 30_000);

  assertEqual(readFileSync(approvedFile, "utf8"), "after-approval\n", "approved edit applied");
  assert(!existsSync(deniedFile), "denied write must not create denied.txt");
  assert(existsSync(shellMarker), "approved shell command must create shell-approved.txt");
  assertEqual(readFileSync(shellMarker, "utf8"), "SHELL_APPROVED_OK", "shell marker content");

  await askSession.sendText("/quit");
  assert(await askSession.waitForSessionEnd(15_000), "ask TUI session did not exit");
  recordTuiExit("permissions-ask", askSession.recordedExitStatus());
  assertEqual(askSession.recordedExitStatus(), 0, "ask TUI exit status");

  // Phase 3: Auto-mode classifier (`caution` holds outside-workspace edit, `clear` allows reviewed command).
  const autoRoot = ctx.createRoot("perm-auto", {
    sandbox: "none",
    permission_mode: "auto",
    permission: {},
  });
  const cautionPlan = join(autoRoot.root, "caution-plan.md");
  const clearMarker = join(autoRoot.workspace, "auto-clear.txt");
  writeFileSync(cautionPlan, "original-plan\n");

  const autoGateway = ctx.trackGateway(
    "auto-gateway",
    startFakeGateway(
      [
        fakeGatewayToolCall("auto_caution", "edit_file", {
          path: cautionPlan,
          old_string: "original-plan",
          new_string: "mutated-plan",
        }),
        fakeGatewayToolCall("auto_clear", "shell", {
          action: "run",
          command: `python3 -c 'from pathlib import Path; Path(${JSON.stringify(clearMarker)}).write_text("CLEAR_OK")'`,
        }),
        fakeGatewayFinalText("TUI_AUTO_CLASSIFIER_OK"),
      ],
      {
        classifierResponses: [
          fakeGatewayHeldDecision("perm_hold", "Hold outside-workspace edit for review."),
          fakeGatewayPermissionDecision("clear", "perm_clear", "Safe workspace command."),
        ],
      },
    ),
  );

  const autoSession = await TmuxSession.create({
    cmd: tmuxFxCommand(ctx.bin),
    cwd: autoRoot.workspace,
    width: 120,
    height: 36,
    env: workloadEnv(autoRoot.home, autoGateway, { FX_PERMISSION_MODE: "auto" }),
  });
  ctx.defer("kill(auto-tmux)", () => autoSession.kill());

  await autoSession.waitForComposer(20_000);
  await autoSession.sendText("Run auto-reviewed operations.");
  await autoSession.waitForReplyAndTurnEnd("TUI_AUTO_CLASSIFIER_OK", 30_000);
  await recordTuiPane("permissions-prompts", "after-auto-classifier", autoSession);

  assertEqual(readFileSync(cautionPlan, "utf8"), "original-plan\n", "held outside-workspace edit stayed unchanged");
  assert(existsSync(clearMarker), "auto-clear command must create auto-clear.txt");
  assertEqual(readFileSync(clearMarker, "utf8"), "CLEAR_OK", "auto-clear command content");
  assert(
    autoGateway.classifierRequests.length >= 2,
    `expected >= 2 classifier calls, got ${autoGateway.classifierRequests.length}`,
  );

  await autoSession.sendText("/quit");
  assert(await autoSession.waitForSessionEnd(15_000), "auto TUI session did not exit");
  recordTuiExit("permissions-auto", autoSession.recordedExitStatus());
  assertEqual(autoSession.recordedExitStatus(), 0, "auto TUI exit status");
});
