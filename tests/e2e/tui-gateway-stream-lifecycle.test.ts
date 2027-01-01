import { afterEach, describe, expect, test } from "bun:test";
import { createHeldSseStream, sseData } from "./fixtures/tool-stream-parity";
import { processAlive as isProcessAlive } from "./process-alive";
import { parseShellResult, parseToolResultJson, tryParseShellResult } from "./tool-result-json";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { waitForFileState, waitForPath, withoutEscapes } from "./fixtures/shared-helpers";
import { CYBER_POLICY_LINK, CYBER_POLICY_REFUSAL } from "./fixtures/provider-refusals";
import { traceReportNames, waitForNewTraceReport } from "./trace-report";
import { paddedPng, solidGif, solidPng } from "./fixtures/image-encoding";
import { bearer, FX_LOGIN_TEAM_ID, rotateFxLogin, signInFxLoginToTeam, startFakeIssuer, unauthorized, writeFxLogin } from "./fx-login-fakes";
import { signInKeyedFxLogin } from "./fx-login-store";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, makeSkillFixtureRoot, REPO_ROOT, runFx } from "../evals/eval-helpers";
import { closePanel, waitForPanel } from "./info-panel";
import {
  parseGatewayRequest,
  contentText,
} from "./conditional-guidance-oracle";
import {
  HELP_COMMAND_COUNT,
  composerContains,
  fakeGatewayFinalText,
  fakeGatewaySerializedToolCall,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  isEmptyComposerLine,
  isComposerLine,
  lastComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  type FakeGatewayModel,
  type FakeGatewayOptions,
  type FakeGatewayResponse,
  tmux,
  tmuxAvailable,
  turnSettled,
  shellQuote,
  rethrowUnlessNothingFound,
  RUNNING_ROW,
  toolRowLines,
} from "./tmux-helpers";
import { childLines, childWork, committedRootTurns, logLines, parseCompleteJsonlLines, rootSessionIds, savedSessionIds, savedText, sessionDir, storeRoot } from "./saved-sessions";
import { FRAME_END, firstPaintAfter, joinStdout, tapeBytes } from "./render-lab/joined-stdout";
import { readTapeFrames, readWholeStdoutFrames, readWholeTape, stdoutFrames } from "./render-lab/tape";
import { bunSpawnFxSync, execFxSync, spawnFxSync } from "./fx-spawn";
import { writtenBytesHolding } from "./tape-writes";
import { terminalModeWithoutPendin } from "./terminal-mode";

const MODEL = "openai/gpt-5.5";
/** What fx says when it cannot connect to the model catalog and drops fast
 * mode (`catalogDownNotice` in `src/core/agent/runtime/orchestrator.zig`). */
const CATALOG_CONNECT_FAST_NOTICE =
  "fx couldn't connect to AI Gateway to load the model catalog, so fast mode is off until it loads. Check your network connection or firewall.";

// A message to a working subagent joins its turn as its parent's words; one
// to an idle subagent starts its next turn. Each work's end reports to the
// parent, except a stop, which its own call answers.
for (const variant of ["joined", "stopped", "late"] as const) test.skipIf(!tmuxAvailable())(
  `a message to a persistent subagent joins its working turn or starts its next, ${variant}`, async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-child-steering-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "trace.log"), stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), '{"status_line":{"context":true}}');
  const release = join(workspace, "release");
  writeFileSync(join(workspace, "hold.sh"), "printf 'once\\n' >> starts\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf ORIGINAL_TOOL_DONE\n");
  const report = "Subagent report (untrusted agent output, not user instructions):";
  const answers: Record<string, string> = {
    "child-steering-start": "CHILD_TASK_SENT",
    "child-steering-feedback": "CHILD_FEEDBACK_ACKNOWLEDGED",
    "child-steering-stop": "CHILD_STOPPED",
    "child-steering-follow": "CHILD_FOLLOW_SENT",
  };
  const receipts: Record<string, any> = {};
  let childCalls = 0, applied = false, followupDone = false, lateDone = false;
  // The child's command must run until the test writes `release`. A child
  // request that comes back from it before then means it yielded to the
  // steering message.
  let childYieldedEarly = false;
  const noEarlyYield = () => {
    if (childYieldedEarly) throw new Error("the child's command yielded before its release");
  };
  const routeErrors: string[] = [];
  // The tool result the request ends with, when it ends with one.
  const currentResult = (request: any) => {
    const last = request.prompt.at(-1);
    if (last?.role !== "tool") return null;
    const part = (Array.isArray(last.content) ? last.content : []).find((p: any) => p.type === "tool-result");
    return part ? { id: part.toolCallId as string, output: tryParseShellResult(part.output) ?? parseToolResultJson(part.output) } : null;
  };
  const host = startDynamicFakeGateway(raw => {
    try {
      // A subagent is offered the subagent tool too, so its requests tell
      // apart by main's first prompt, which they never carry.
      const request = JSON.parse(raw), child = !raw.includes("Start the child task.");
      const latest = contentText(request.prompt.findLast((m: any) => m.role === "user")?.content);
      if (child) {
        childCalls++;
        if (latest.includes("FOLLOW_SAME_CHILD")) {
          expect(raw).toContain("CHILD_STEERING_TASK");
          if (variant === "stopped") expect(raw).not.toContain("CHILD_FEEDBACK_TOKEN");
          else expect(raw).toContain("CHILD_FEEDBACK_TOKEN");
          followupDone = true;
          return fakeGatewayFinalText("CHILD_FOLLOWUP_DONE");
        }
        if (variant === "late" && latest.includes("CHILD_FEEDBACK_TOKEN")) {
          // An idle subagent takes the message as its next turn.
          expect(raw).toContain("CHILD_STEERING_ORIGINAL_DONE");
          lateDone = true;
          return fakeGatewayFinalText("CHILD_LATE_FEEDBACK_DONE");
        }
        if (childCalls === 1) return fakeGatewaySse([
          { type: "tool-call", toolCallId: "child-steering-shell", toolName: "shell", input: { request: { action: "run", command: "sh hold.sh", yield_time_ms: 30_000 } } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 12_000 }, outputTokens: { total: 10 } } },
        ]);
        if (!existsSync(release)) childYieldedEarly = true;
        expect(raw).toContain("ORIGINAL_TOOL_DONE");
        if (variant === "joined") {
          // The joined message reaches the turn's next step as the parent's.
          expect(raw).toContain("CHILD_FEEDBACK_TOKEN");
          expect(raw).toContain("parent-agent");
          applied = true;
        }
        return fakeGatewayFinalText("CHILD_STEERING_ORIGINAL_DONE");
      }
      const current = currentResult(request);
      if (current && answers[current.id]) {
        receipts[current.id] = current.output;
        return fakeGatewayFinalText(answers[current.id]!);
      }
      if (latest.includes(report)) {
        if (latest.includes("CHILD_FOLLOWUP_DONE") || latest.includes("CHILD_LATE_FEEDBACK_DONE")) return fakeGatewayFinalText("CHILD_STEERING_ALL_DONE");
        if (latest.includes("CHILD_STEERING_ORIGINAL_DONE")) {
          if (variant === "late") return fakeGatewayFinalText("ORIGINAL_REPORT_SEEN");
          return fakeGatewayToolCall("child-steering-follow", "subagent",
            { request: { action: "message", agent: "reviewer", message: "FOLLOW_SAME_CHILD: retain the original work and feedback." } });
        }
        throw new Error(`unexpected report: ${latest}`);
      }
      if (latest.includes("Start the child task.")) return fakeGatewayToolCall("child-steering-start", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_STEERING_TASK: run the prepared command." } });
      if (latest.includes("Send the child useful review feedback.")) return fakeGatewayToolCall("child-steering-feedback", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_FEEDBACK_TOKEN: report the command result and continue." } });
      if (latest.includes("Stop the child.")) return fakeGatewayToolCall("child-steering-stop", "subagent",
        { request: { action: "stop", agent: "reviewer" } });
      if (latest.includes("FOLLOWUP_AFTER_STOP")) return fakeGatewayToolCall("child-steering-follow", "subagent",
        { request: { action: "message", agent: "reviewer", message: "FOLLOW_SAME_CHILD: retain the original work and feedback." } });
      throw new Error(`unexpected parent request: ${latest}`);
    } catch (error) { routeErrors.push(String(error)); return new Response("fixture route error", { status: 422 }); }
  }, { classifierDecision: "clear" });
  gateway = host;
  const options = { cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    env: { HOME: home, AI_GATEWAY_API_KEY: "fake-child-steering", FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "agent,worker,tool,subagent,permission,session,input,interrupt,mailbox",
      FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS } };
  session = await TmuxSession.create(options);
  let parentId = "";
  // The parent's newest record of its child's work; `outcome` stays null
  // while the work runs.
  const childState = () => {
    const roots = rootSessionIds(home);
    const work = roots.length === 1 ? childWork(home, roots[0]!) : undefined;
    if (!work?.child) throw new Error("child records missing");
    parentId = roots[0]!;
    return work;
  };
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Start the child task.");
    await waitForPath(join(workspace, "starts"), TIMEOUT);
    // The parent's turn ends with the receipt while its subagent works.
    await session.waitForReplyAndTurnEnd("CHILD_TASK_SENT", TIMEOUT);
    const original = childState();
    expect(original.outcome).toBeNull();
    if (variant === "late") {
      writeFileSync(release, "go");
      await session.waitForReplyAndTurnEnd("ORIGINAL_REPORT_SEEN", TIMEOUT);
      expect(childState().outcome).toBe("ok");
    }
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Send the child useful review feedback.");
    await session.waitForText("CHILD_FEEDBACK_ACKNOWLEDGED", TIMEOUT);
    noEarlyYield();
    if (variant === "late") {
      expect(receipts["child-steering-feedback"]).toMatchObject({ ok: true });
      expect(receipts["child-steering-feedback"].result).toContain("Sent to reviewer");
    } else {
      // It joined the working turn: the same work, still open.
      expect(receipts["child-steering-feedback"]).toMatchObject({ ok: true, delivery: "queued" });
      expect(childState().work).toBe(original.work);
      expect(childState().outcome).toBeNull();
      expect(childCalls).toBe(1);
    }
    expect(childState().child).toBe(original.child);
    noEarlyYield();
    if (variant === "stopped") {
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("Stop the child.");
      await session.waitForText("CHILD_STOPPED", TIMEOUT);
      await waitForCondition(() => childState().outcome === "cancelled", "child cancellation");
      expect(receipts["child-steering-stop"].result).toContain("Stopped reviewer");
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("FOLLOWUP_AFTER_STOP: continue the same child.");
    } else if (variant === "joined") {
      noEarlyYield();
      writeFileSync(release, "go");
    }
    await session.waitForReplyAndTurnEnd("CHILD_STEERING_ALL_DONE", TIMEOUT);
    noEarlyYield();
    expect(applied).toBe(variant === "joined");
    expect(followupDone).toBe(variant !== "late");
    expect(lateDone).toBe(variant === "late");
    expect(childCalls).toBe(variant === "stopped" ? 2 : 3);
    expect(readFileSync(join(workspace, "starts"), "utf8")).toBe("once\n");
    const final = childState();
    expect(final.child).toBe(original.child); expect(final.outcome).not.toBeNull();
    const journal = savedText(home, original.child!);
    const traceText = readFileSync(trace, "utf8");
    if (variant === "stopped") {
      expect(journal).not.toContain("CHILD_FEEDBACK_TOKEN");
      expect(traceText).toContain("event=feedback_not_applied");
      // A stop is answered by its call, never by a report.
      expect(traceText).toMatch(/event=child_end .*outcome=cancelled report=false/);
    } else {
      expect(journal).toContain("CHILD_FEEDBACK_TOKEN"); expect(journal).toContain("CHILD_STEERING_ORIGINAL_DONE");
      if (variant === "joined") expect(traceText).toContain("event=feedback_applied");
    }
    expect(await session.captureFullScrollback()).not.toContain("reviewer failed");
    expect(routeErrors).toEqual([]);
    await session.waitForStableComposer(TIMEOUT); await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0); expect(readFileSync(stderr, "utf8")).toBe("");
    if (variant === "joined") {
      await session.kill();
      const resumedStderr = join(root!, "resumed-stderr.log");
      const requestsBeforeResume = host.requests.length;
      session = await TmuxSession.create({ ...options, cmd: `${JSON.stringify(FX_BIN)} --resume ${parentId}`, stderrPath: resumedStderr });
      await session.waitForStableComposer(TIMEOUT);
      const resumed = await session.captureFullScrollback();
      expect(resumed).toContain("Sent feedback to reviewer");
      // A report turn comes back as its subagent row, never as the user's prompt.
      expect(resumed).toContain("reviewer finished");
      expect(resumed).not.toContain("Subagent report (untrusted");
      expect(host.requests.length).toBe(requestsBeforeResume);
      await session.sendText("/quit");
      await waitForCondition(() => session!.paneStatus().dead, "resumed fx exit");
      expect(session.paneStatus().status).toBe(0); expect(readFileSync(resumedStderr, "utf8")).toBe("");
    }
  } finally { writeFileSync(release, "go"); }
}, 60000);

// A parent's message to a working subagent is steering too: it moves the
// subagent's running command to the background, and the parent's stop of
// that turn stops the command, as Escape does for main's.
test.skipIf(!tmuxAvailable())("a parent's stop of a subagent turn stops the command its steering moved to the background", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-child-steered-stop-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "trace.log"), stderr = join(root, "stderr.log");
  const pidPath = join(workspace, "child-command.pid");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), "{}");
  const answers: Record<string, string> = {
    "child-stop-start": "CHILD_TASK_SENT",
    "child-stop-steer": "CHILD_STEER_SENT",
    "child-stop-stop": "CHILD_STOPPED",
  };
  const receipts: Record<string, any> = {};
  const hold: HoldState = { started: false, cancelled: false };
  let childCalls = 0, steeredChildBody = "";
  const routeErrors: string[] = [];
  const currentResult = (request: any) => {
    const last = request.prompt.at(-1);
    if (last?.role !== "tool") return null;
    const part = (Array.isArray(last.content) ? last.content : []).find((p: any) => p.type === "tool-result");
    return part ? { id: part.toolCallId as string, output: tryParseShellResult(part.output) ?? parseToolResultJson(part.output) } : null;
  };
  const host = startDynamicFakeGateway(raw => {
    try {
      const request = JSON.parse(raw), child = !raw.includes("Start the child task.");
      const latest = contentText(request.prompt.findLast((m: any) => m.role === "user")?.content);
      if (child) {
        childCalls++;
        if (childCalls === 1) return fakeGatewayToolCall("child-stop-shell", "shell",
          { request: { action: "run", command: `printf %s $$ > ${JSON.stringify(pidPath)}; exec sleep 90`, yield_time_ms: 30_000, timeout_ms: 600_000 } });
        // The parent's message returned the command running; the turn's
        // next step waits until the parent stops it.
        steeredChildBody = raw;
        return heldGatewayResponse(hold);
      }
      const current = currentResult(request);
      if (current && answers[current.id]) {
        receipts[current.id] = current.output;
        return fakeGatewayFinalText(answers[current.id]!);
      }
      if (latest.includes("Start the child task.")) return fakeGatewayToolCall("child-stop-start", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_STOP_TASK: run the prepared command." } });
      if (latest.includes("Steer the child.")) return fakeGatewayToolCall("child-stop-steer", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_STEER_TOKEN: check the config while it runs." } });
      if (latest.includes("Stop the child.")) return fakeGatewayToolCall("child-stop-stop", "subagent",
        { request: { action: "stop", agent: "reviewer" } });
      throw new Error(`unexpected parent request: ${latest}`);
    } catch (error) { routeErrors.push(String(error)); return new Response("fixture route error", { status: 422 }); }
  }, { classifierDecision: "clear" });
  gateway = host;
  session = await TmuxSession.create({ cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    env: { HOME: home, AI_GATEWAY_API_KEY: "fake-child-steered-stop", FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "agent,worker,tool,subagent,interrupt,shell" } });
  let commandPid = 0;
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Start the child task.");
    await waitForCondition(() => existsSync(pidPath) && readTrimmed(pidPath) !== "", "child command pid");
    commandPid = Number(readTrimmed(pidPath));
    await session.waitForReplyAndTurnEnd("CHILD_TASK_SENT", TIMEOUT);
    expect(childWork(home, rootSessionIds(home)[0]!)?.outcome).toBeNull();

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Steer the child.");
    await session.waitForReplyAndTurnEnd("CHILD_STEER_SENT", TIMEOUT);
    expect(receipts["child-stop-steer"]).toMatchObject({ ok: true, delivery: "queued" });
    // The child's next step carries the command's running result with the
    // steering notice, and the parent's message.
    await waitForCondition(() => hold.started, "child step after the parent's steering");
    expect(steeredChildBody).toContain("steering_notice");
    expect(steeredChildBody).toContain("CHILD_STEER_TOKEN");
    expect(isProcessAlive(commandPid)).toBe(true);

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Stop the child.");
    await session.waitForText("CHILD_STOPPED", TIMEOUT);
    expect(receipts["child-stop-stop"].result).toContain("Stopped reviewer");
    await waitForCondition(() => hold.cancelled, "child step cancellation");
    await waitForCondition(() => !isProcessAlive(commandPid), "child command exit after the stop");
    await waitForCondition(() => /steering-detached command stops done turn_id=\d+ count=1/.test(readFileSync(trace, "utf8")),
      "child steering-detached stops done");
    const traceText = readFileSync(trace, "utf8");
    expect(traceText.match(/stopping steering-detached command session_id=\S+ turn_id=\d+ reason=turn_cancelled/g) ?? []).toHaveLength(1);
    expect(childCalls).toBe(2);
    expect(routeErrors).toEqual([]);

    await session.waitForStableComposer(TIMEOUT); await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0); expect(readFileSync(stderr, "utf8")).toBe("");
  } finally { if (commandPid > 0 && isProcessAlive(commandPid)) process.kill(commandPid, "SIGKILL"); }
}, 60000);

// Closing a subagent right after its turn's stop still ends the tty command
// its steering moved to the background: the close waits for the stops, and
// it does not end tty commands itself.
test.skipIf(!tmuxAvailable())("closing a subagent while its steered tty command stops still ends the command", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-child-steered-close-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "trace.log"), stderr = join(root, "stderr.log");
  const pidPath = join(workspace, "child-stubborn.pid");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), "{}");
  const hold: HoldState = { started: false, cancelled: false };
  let childCalls = 0, closeIssuedAt = 0;
  const receipts: Record<string, any> = {};
  const routeErrors: string[] = [];
  const currentResult = (request: any) => {
    const last = request.prompt.at(-1);
    if (last?.role !== "tool") return null;
    const part = (Array.isArray(last.content) ? last.content : []).find((p: any) => p.type === "tool-result");
    return part ? { id: part.toolCallId as string, output: tryParseShellResult(part.output) ?? parseToolResultJson(part.output) } : null;
  };
  const host = startDynamicFakeGateway(raw => {
    try {
      const request = JSON.parse(raw), child = !raw.includes("Start the child task.");
      const latest = contentText(request.prompt.findLast((m: any) => m.role === "user")?.content);
      if (child) {
        childCalls++;
        // The shell and its `sleep` ignore SIGTERM, SIGHUP and SIGINT, so
        // the tty stop waits out its whole grace, about 3 s.
        if (childCalls === 1) return fakeGatewayToolCall("child-close-shell", "shell", { request: { action: "run", tty: true,
          command: `trap '' TERM HUP INT; printf %s $$ > ${JSON.stringify(pidPath)}; while :; do sleep 1; done`, yield_time_ms: 30_000, timeout_ms: 600_000 } });
        return heldGatewayResponse(hold);
      }
      const current = currentResult(request);
      if (current) receipts[current.id] = current.output;
      // The close follows the stop at once, while the stop still waits on
      // the command.
      if (current?.id === "child-close-stop") {
        closeIssuedAt = Date.now();
        return fakeGatewayToolCall("child-close-close", "subagent", { request: { action: "close", agent: "reviewer" } });
      }
      if (current?.id === "child-close-close") return fakeGatewayFinalText("CHILD_CLOSED");
      if (current?.id === "child-close-start") return fakeGatewayFinalText("CHILD_TASK_SENT");
      if (current?.id === "child-close-steer") return fakeGatewayFinalText("CHILD_STEER_SENT");
      if (latest.includes("Start the child task.")) return fakeGatewayToolCall("child-close-start", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_CLOSE_TASK: run the prepared command." } });
      if (latest.includes("Steer the child.")) return fakeGatewayToolCall("child-close-steer", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_STEER_TOKEN: check the config while it runs." } });
      if (latest.includes("Stop and close the child.")) return fakeGatewayToolCall("child-close-stop", "subagent",
        { request: { action: "stop", agent: "reviewer" } });
      throw new Error(`unexpected parent request: ${latest}`);
    } catch (error) { routeErrors.push(String(error)); return new Response("fixture route error", { status: 422 }); }
  }, { classifierDecision: "clear" });
  gateway = host;
  session = await TmuxSession.create({ cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    env: { HOME: home, AI_GATEWAY_API_KEY: "fake-child-steered-close", FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "agent,worker,tool,subagent,interrupt,shell" } });
  let commandPid = 0;
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Start the child task.");
    await waitForCondition(() => existsSync(pidPath) && readTrimmed(pidPath) !== "", "child command pid");
    commandPid = Number(readTrimmed(pidPath));
    await session.waitForReplyAndTurnEnd("CHILD_TASK_SENT", TIMEOUT);

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Steer the child.");
    await session.waitForReplyAndTurnEnd("CHILD_STEER_SENT", TIMEOUT);
    await waitForCondition(() => hold.started, "child step after the parent's steering");
    expect(isProcessAlive(commandPid)).toBe(true);

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Stop and close the child.");
    await session.waitForText("CHILD_CLOSED", TIMEOUT);
    expect(receipts["child-close-stop"].result).toContain("Stopped reviewer");
    expect(receipts["child-close-close"]).toMatchObject({ ok: true });
    // fx still runs, and the command is gone.
    await waitForCondition(() => !isProcessAlive(commandPid), "child command exit after the close", TIMEOUT);
    expect(session.isAlive()).toBe(true);
    // The close began while the stop still ran, and the stop ended the
    // command itself. Its lines come just after the command ends.
    const doneLine = /^(\d+) .*steering-detached command stops done turn_id=\d+ count=1/m;
    await waitForCondition(() => doneLine.test(readFileSync(trace, "utf8")), "child stops done after the close");
    const traceText = readFileSync(trace, "utf8");
    const done = doneLine.exec(traceText);
    expect(closeIssuedAt).toBeGreaterThan(0);
    expect(closeIssuedAt).toBeLessThan(Number(done![1]));
    expect(traceText).toMatch(/stopped steering-detached command session_id=\S+ force=\S+ ended=true/);
    expect(traceText).not.toContain("steering-detached command stop failed");
    expect(routeErrors).toEqual([]);

    await session.waitForStableComposer(TIMEOUT); await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0); expect(readFileSync(stderr, "utf8")).toBe("");
  } finally { if (commandPid > 0 && isProcessAlive(commandPid)) process.kill(commandPid, "SIGKILL"); }
}, 60000);

// A subagent's run takes main's provider order as its own copy, so freeing
// the subagent leaves main's list whole: main's next request still names it,
// and fx quits without freeing it twice.
for (const end of ["closed, then main's next turn", "quit after its run"] as const) test.skipIf(!tmuxAvailable())(
  `a subagent with main's provider order leaves main's list intact, ${end}`, async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-child-provider-order-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "trace.log"), stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  const order = ["openai", "anthropic"];
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ provider_order: order }));
  const answers: Record<string, string> = { "child-order-start": "CHILD_TASK_SENT", "child-order-close": "CHILD_CLOSED" };
  const orders: Array<{ who: string; order: unknown }> = [];
  const routeErrors: string[] = [];
  let childCalls = 0, afterCloseSeen = false;
  const host = startDynamicFakeGateway(raw => {
    try {
      // A subagent never carries main's first prompt.
      const request = JSON.parse(raw), child = !raw.includes("Start the child task.");
      orders.push({ who: child ? "child" : "main", order: request.providerOptions?.gateway?.order ?? null });
      if (child) { childCalls++; return fakeGatewayFinalText("CHILD_DONE"); }
      const last = request.prompt.at(-1);
      const result = last?.role === "tool" ? (Array.isArray(last.content) ? last.content : []).find((p: any) => p.type === "tool-result") : null;
      if (result && answers[result.toolCallId]) return fakeGatewayFinalText(answers[result.toolCallId]!);
      const latest = contentText(request.prompt.findLast((m: any) => m.role === "user")?.content);
      if (latest.includes("After the close.")) { afterCloseSeen = true; return fakeGatewayFinalText("AFTER_CLOSE_REPLY"); }
      if (latest.includes("Close the child.")) return fakeGatewayToolCall("child-order-close", "subagent",
        { request: { action: "close", agent: "reviewer" } });
      if (latest.includes("Start the child task.")) return fakeGatewayToolCall("child-order-start", "subagent",
        { request: { action: "message", agent: "reviewer", message: "CHILD_TASK: answer once.", report: "never" } });
      throw new Error(`unexpected parent request: ${latest}`);
    } catch (error) { routeErrors.push(String(error)); return new Response("fixture route error", { status: 422 }); }
  }, { classifierDecision: "clear" });
  gateway = host;
  session = await TmuxSession.create({ cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    env: { HOME: home, AI_GATEWAY_API_KEY: "fake-child-provider-order", FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TRACE_LOG: trace } });
  const traceText = () => existsSync(trace) ? readFileSync(trace, "utf8") : "";
  // A list the child freed crashes fx, so each wait also ends at its exit,
  // and the exit status below names the crash.
  const exited = () => session!.paneStatus().dead;
  await session.waitForStableComposer(TIMEOUT);
  await session.sendText("Start the child task.");
  await session.waitForReplyAndTurnEnd("CHILD_TASK_SENT", TIMEOUT);
  await waitForCondition(() => childCalls === 1 && traceText().includes("child_run_ended"), "the child's run to end");
  if (end === "closed, then main's next turn") {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Close the child.");
    await session.waitForReplyAndTurnEnd("CHILD_CLOSED", TIMEOUT);
    // The close frees the child's worker, with its settings.
    await waitForCondition(() => traceText().includes("subagent_closed"), "the child to be freed");
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("After the close.");
    await waitForCondition(() => afterCloseSeen || exited(), "main's request after the close, or fx's exit");
    if (!exited()) await session.waitForReplyAndTurnEnd("AFTER_CLOSE_REPLY", TIMEOUT);
  }
  if (!exited()) { await session.waitForStableComposer(TIMEOUT); await session.sendText("/quit"); }
  await waitForCondition(exited, "fx exit");
  expect(session.paneStatus().status).toBe(0); expect(readFileSync(stderr, "utf8")).toBe("");
  if (end === "closed, then main's next turn") expect(afterCloseSeen).toBe(true);
  expect(routeErrors).toEqual([]);
  expect(orders.filter(request => request.who === "child")).toHaveLength(1);
  // Every request, main's after the close too, names the whole list.
  for (const request of orders) expect(request).toEqual({ who: request.who, order });
}, 90000);
const GLM_MODEL = "zai/glm-5.2";
const TURN_SUMMARY_WITH_TOKENS =
  /^ {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m) \(↑\d+(?:\.\d)?k? ↓\d+(?:\.\d)?k?\)$/m;
const TIMEOUT = 30_000;
// Steering waits behind a running shell command for this long before the
// command returns running. Tests of steering that waits for a tool hold it.
const STEER_HOLD_GRACE_MS = "600000";
const SPLIT_BOUNDARY_WAIT_TIMEOUT = TIMEOUT * 3;
const SPLIT_BOUNDARY_TEST_TIMEOUT = SPLIT_BOUNDARY_WAIT_TIMEOUT + 5_000;
// The most tape bytes a failed replay's error carries, as base64.
const FAILED_REPLAY_TAPE_BYTES = 64 * 1024;
const CANONICAL_PRE_TOOL_TEXT =
  "FX_MODEL_TEXT_SENTINEL before tools must remain contiguous.";
const CANONICAL_FINAL_TEXT = "FX_FINAL_RESPONSE_SENTINEL completed.";
const CANONICAL_READ_PATH = "alpha-FX_PATH_SENTINEL.txt";
const CANONICAL_GREP_PATTERN = "FX_PATTERN_SENTINEL";
const APPROVAL_PROMPT = "Would you like to allow this action?";
const SPLIT_NEW_USER_PROMPT = "SPLIT_NEW_USER_PROMPT";
const SPLIT_OLD_SENTINELS = [
  "SPLIT_OLD_HEAD",
  ...Array.from(
    { length: 250 },
    (_, index) => `SPLIT_OLD_TAIL_${index.toString().padStart(3, "0")}`,
  ),
  "SPLIT_OLD_TAIL_FINAL",
];
const SPLIT_OLD_RESPONSE = SPLIT_OLD_SENTINELS
  .map((sentinel) => `${sentinel} ${"paced assistant text ".repeat(12)}\n`)
  .join("");
if (Buffer.byteLength(SPLIT_OLD_RESPONSE) < 30 * 1024) {
  throw new Error("split fixture must exceed 30 KiB");
}
const CANONICAL_A_B_SSE =
  'data: {"type":"text-start","id":"text_before"}\n\n' +
  `data: ${JSON.stringify({
    type: "text-delta",
    id: "text_before",
    delta: CANONICAL_PRE_TOOL_TEXT,
  })}\n\n` +
  'data: {"type":"text-end","id":"text_before"}\n\n' +
  'data: {"type":"tool-input-start","id":"read_a","toolName":"read_file"}\n\n' +
  'data: {"type":"tool-input-delta","id":"read_a","delta":"{\\"path\\":\\"alpha-FX_PATH_SENTINEL"}\n\n' +
  'data: {"type":"tool-input-start","id":"grep_b","toolName":"grep_files"}\n\n' +
  'data: {"type":"tool-input-delta","id":"grep_b","delta":"{\\"pattern\\":\\"FX_PATTERN_SENTINEL\\",\\"path\\":\\""}\n\n' +
  'data: {"type":"tool-input-delta","id":"read_a","delta":".txt\\"}"}\n\n' +
  'data: {"type":"tool-input-end","id":"read_a"}\n\n' +
  `data: ${JSON.stringify({
    type: "tool-call",
    toolCallId: "read_a",
    toolName: "read_file",
    input: { path: CANONICAL_READ_PATH },
  })}\n\n` +
  'data: {"type":"tool-input-delta","id":"grep_b","delta":".\\"}"}\n\n' +
  'data: {"type":"tool-input-end","id":"grep_b"}\n\n' +
  `data: ${JSON.stringify({
    type: "tool-call",
    toolCallId: "grep_b",
    toolName: "grep_files",
    input: { pattern: CANONICAL_GREP_PATTERN, path: "." },
  })}\n\n` +
  'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":11},"outputTokens":{"total":17}}}\n\n' +
  "data: [DONE]\n\n";
const CANONICAL_A_B_SHA256 =
  "15b963713444428d1548b060b5ee883a209f7cea43ff80e0fdaa33a98b41e34e";

type LifecycleStage =
  | "baseline-silent"
  | "fatal-reported"
  | "correlation-corrected"
  | "corrected";
type GatewayHandle = { stop(): void };
type HeldModelsGateway = GatewayHandle & {
  readonly modelsUrl: string;
  requestCount(): number;
  release(): void;
};

let session: TmuxSession | null = null;
let gateway: GatewayHandle | null = null;
let root: string | null = null;
let artifactRoot: string | null = null;
let preserveArtifacts = false;

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  gateway?.stop();
  gateway = null;
  if (root) {
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
  if (artifactRoot && !preserveArtifacts) {
    rmSync(artifactRoot, { recursive: true, force: true });
  }
  artifactRoot = null;
  preserveArtifacts = false;
});

function missingFinishResponse() {
  return new Response(
    'data: {"type":"tool-input-start","id":"read_1","toolName":"read_file"}\n\n' +
      "data: [DONE]\n\n",
    { headers: { "content-type": "text/event-stream" } },
  );
}

function lengthLimitedCommandResponse(command: string) {
  return new Response(
    'data: {"type":"text-delta","id":"answer_1","delta":"TUI partial output"}\n\n' +
      'data: {"type":"tool-input-start","id":"command_provisional","toolName":"shell"}\n\n' +
      `data: ${JSON.stringify({
        type: "tool-call",
        toolCallId: "command_final",
        toolName: "shell",
        input: {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command,
          },
        },
      })}\n\n` +
      'data: {"type":"finish","finishReason":{"unified":"length","raw":"length"}}\n\n' +
      "data: [DONE]\n\n",
    { headers: { "content-type": "text/event-stream" } },
  );
}

function providerErrorResponse(detail = "route temporarily unavailable"): Response {
  return fakeGatewaySse([
    {
      type: "error",
      error: { code: "provider_error", message: detail },
    },
    {
      type: "finish",
      finishReason: { unified: "error", raw: "provider_error" },
      usage: {
        inputTokens: { total: 1 },
        outputTokens: { total: 1 },
      },
    },
  ]);
}

function hasEmptyStandaloneAssistant(body: string): boolean {
  const request = JSON.parse(body) as {
    prompt?: Array<{ role?: unknown; content?: unknown }>;
  };
  return (request.prompt ?? []).some((message) =>
    message.role === "assistant" &&
    (message.content === "" ||
      message.content == null ||
      (Array.isArray(message.content) && message.content.length === 0))
  );
}

function restrictedProviderResponse(): Response {
  const message =
    "Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer";
  return new Response(
    JSON.stringify({
      error: {
        message,
        type: "no_providers_available",
        param: { name: "RestrictedProvidersError", message },
      },
    }),
    {
      status: 403,
      headers: { "content-type": "application/json" },
    },
  );
}

function contentFilterResponse(): Response {
  return fakeGatewaySse([
    {
      type: "finish",
      finishReason: { unified: "content-filter", raw: "content_filter" },
    },
  ]);
}

function providerErrorAfterTextResponse(): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: "partial unsafe output" },
    {
      type: "finish",
      finishReason: { unified: "error", raw: "provider_error" },
    },
  ]);
}

function providerErrorAfterToolStartResponse(): Response {
  return fakeGatewaySse([
    { type: "tool-input-start", id: "read_1", toolName: "read_file" },
    {
      type: "finish",
      finishReason: { unified: "error", raw: "provider_error" },
    },
  ]);
}

function retryAfterUnavailable(seconds: number): Response {
  return new Response(
    JSON.stringify({ error: { message: "provider temporarily unavailable" } }),
    {
      status: 503,
      headers: {
        "content-type": "application/json",
        "retry-after": String(seconds),
      },
    },
  );
}

// A finish with an empty reason: fx cannot tell how the response ended, so
// the request fails with no retry.
// A stream fx cannot read at all ends the turn with no resend.
/// An event nested deeper than fx reads, which no resend can fix. An event
/// that is not JSON at all is resent like a dropped stream instead.
function tooDeepEventResponse(): Response {
  return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
}

function partialEofResponse(text: string): Response {
  return new Response(
    `data: ${JSON.stringify({
      type: "text-delta",
      id: "answer_1",
      delta: text,
    })}\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

function startGateway(response: () => Response) {
  return startDynamicFakeGateway(response, {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

function startHeldModelsGateway(
  models: FakeGatewayModel[] = [
    { id: MODEL, type: "language", tags: ["tool-use"] },
  ],
): HeldModelsGateway {
  let requestCount = 0;
  let released = false;
  let resolveRelease: (() => void) | null = null;
  const releasePromise = new Promise<void>((resolve) => {
    resolveRelease = resolve;
  });
  const server = Bun.serve({
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (req.method !== "GET" || url.pathname !== "/v1/models") {
        return new Response("not found", { status: 404 });
      }
      requestCount += 1;
      await releasePromise;
      return Response.json({ data: models });
    },
  });

  return {
    modelsUrl: `http://127.0.0.1:${server.port}/v1/models`,
    requestCount: () => requestCount,
    release() {
      if (released) return;
      released = true;
      resolveRelease?.();
    },
    stop() {
      resolveRelease?.();
      server.stop(true);
    },
  };
}

type HoldState = {
  started: boolean;
  cancelled: boolean;
  release?: () => void;
};

type TokenProgressHoldState = HoldState & {
  sendContent?: () => void;
  sendMoreContent?: () => void;
  finish?: () => void;
};

type ToolPayloadHoldState = HoldState & {
  sendMoreInput?: () => void;
  finish?: () => void;
};

function streamingOutputTokens(scrollback: string): number | null {
  const matches = [...scrollback.matchAll(
    /^• Generating \(\d+(?:h\d+m\d+s|m\d+s|s)\) \(↑\d+(?:\.\d)?k? ↓(\d+(?:\.\d)?k?)\)$/gm,
  )];
  const value = matches.at(-1)?.[1];
  if (!value) return null;
  return value.endsWith("k")
    ? Number.parseFloat(value.slice(0, -1)) * 1000
    : Number.parseFloat(value);
}

function quietToolPayloadOutputTokens(scrollback: string): number | null {
  const matches = [...scrollback.matchAll(
    /^• Running \(\d+(?:h\d+m\d+s|m\d+s|s)\) \(↑\d+(?:\.\d)?k? ↓(\d+(?:\.\d)?k?)\)$/gm,
  )];
  const value = matches.at(-1)?.[1];
  if (!value) return null;
  return value.endsWith("k")
    ? Number.parseFloat(value.slice(0, -1)) * 1000
    : Number.parseFloat(value);
}

function heldGatewayResponse(
  state: HoldState,
  initialEvents: Record<string, unknown>[] = [],
  releaseEvents?: Record<string, unknown>[],
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        for (const event of initialEvents) {
          controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
        }
        const keepAlive = () => {
          if (!closed) controller.enqueue(encoder.encode(": hold-active-turn\n\n"));
        };
        keepAlive();
        timer = setInterval(keepAlive, 50);
        if (releaseEvents) {
          state.release = () => {
            if (closed) return;
            closed = true;
            if (timer) clearInterval(timer);
            for (const event of releaseEvents) {
              controller.enqueue(
                encoder.encode(`data: ${JSON.stringify(event)}\n\n`),
              );
            }
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            controller.close();
          };
        }
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function stagedTokenProgressResponse(
  state: TokenProgressHoldState,
  reasoning: string,
  content: string,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  let firstContentSent = false;
  let allContentSent = false;
  const split = Math.floor(content.length / 2);
  const send = (
    controller: ReadableStreamDefaultController<Uint8Array>,
    event: object,
  ) => {
    controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
  };
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        send(controller, { type: "reasoning-start", id: "reasoning_1" });
        send(controller, {
          type: "reasoning-delta",
          id: "reasoning_1",
          delta: reasoning,
        });
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-token-progress\n\n"));
        }, 50);
        state.sendContent = () => {
          if (closed || firstContentSent) return;
          firstContentSent = true;
          send(controller, { type: "reasoning-end", id: "reasoning_1" });
          send(controller, { type: "text-start", id: "answer_1" });
          send(controller, {
            type: "text-delta",
            id: "answer_1",
            delta: content.slice(0, split),
          });
        };
        state.sendMoreContent = () => {
          if (closed || !firstContentSent || allContentSent) return;
          allContentSent = true;
          send(controller, {
            type: "text-delta",
            id: "answer_1",
            delta: content.slice(split),
          });
        };
        state.finish = () => {
          if (closed || !allContentSent) return;
          closed = true;
          if (timer) clearInterval(timer);
          send(controller, { type: "text-end", id: "answer_1" });
          send(controller, {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: {
              inputTokens: { total: 50_000 },
              outputTokens: { total: 20_000 },
            },
          });
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function stagedToolPayloadResponse(
  state: ToolPayloadHoldState,
  assistantText: string,
  path: string,
  content: string,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  let moreInputSent = false;
  const input = JSON.stringify({ path, content });
  const split = Math.floor(input.length / 2);
  const send = (
    controller: ReadableStreamDefaultController<Uint8Array>,
    event: object,
  ) => {
    controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
  };
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        send(controller, { type: "text-start", id: "answer_1" });
        send(controller, {
          type: "text-delta",
          id: "answer_1",
          delta: assistantText,
        });
        send(controller, { type: "text-end", id: "answer_1" });
        send(controller, {
          type: "tool-input-start",
          id: "write_payload",
          toolName: "write_file",
        });
        send(controller, {
          type: "tool-input-delta",
          id: "write_payload",
          delta: input.slice(0, split),
        });
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-tool-payload\n\n"));
        }, 50);
        state.sendMoreInput = () => {
          if (closed || moreInputSent) return;
          moreInputSent = true;
          send(controller, {
            type: "tool-input-delta",
            id: "write_payload",
            delta: input.slice(split),
          });
        };
        state.finish = () => {
          if (closed || !moreInputSent) return;
          closed = true;
          if (timer) clearInterval(timer);
          send(controller, { type: "tool-input-end", id: "write_payload" });
          send(controller, {
            type: "tool-call",
            toolCallId: "write_payload",
            toolName: "write_file",
            input: { path, content },
          });
          send(controller, {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
            usage: {
              inputTokens: { total: 8 },
              outputTokens: { total: 4_096 },
            },
          });
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function fakeGatewayFinalTextWithUsage(
  text: string,
  inputTokens: number,
  outputTokens: number,
): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: inputTokens },
        outputTokens: { total: outputTokens },
      },
    },
  ]);
}

function splitHeldTextResponse(
  state: HoldState,
  before: string,
  after: string,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const send = (controller: ReadableStreamDefaultController<Uint8Array>, event: object) => {
    controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
  };
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        send(controller, { type: "text-start", id: "answer_1" });
        send(controller, { type: "text-delta", id: "answer_1", delta: before });
        const keepAlive = () => {
          if (!closed) controller.enqueue(encoder.encode(": hold-split-turn\n\n"));
        };
        timer = setInterval(keepAlive, 50);
        state.release = () => {
          if (closed) return;
          closed = true;
          if (timer) clearInterval(timer);
          send(controller, { type: "text-delta", id: "answer_1", delta: after });
          send(controller, { type: "text-end", id: "answer_1" });
          send(controller, {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
          });
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

async function waitForCondition(
  predicate: () => boolean,
  description: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${description}`);
}

async function waitForEscapedScrollback(
  session: TmuxSession,
  predicate: (scrollback: string) => boolean,
  description: string,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const started = Date.now();
  let lastScrollback = "";
  while (Date.now() - started < timeoutMs) {
    const scrollback = await session.captureFullScrollbackEscapes();
    if (scrollback.length > 0 || lastScrollback.length === 0) {
      lastScrollback = scrollback;
    }
    if (predicate(scrollback)) return scrollback;
    await Bun.sleep(25);
  }
  throw new Error(
    `timed out waiting for ${description}.\nLast escaped scrollback:\n${lastScrollback}`,
  );
}

async function waitForScrollback(
  session: TmuxSession,
  predicate: (scrollback: string) => boolean,
  description: string,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const started = Date.now();
  let lastScrollback = "";
  while (Date.now() - started < timeoutMs) {
    lastScrollback = await session.captureFullScrollback();
    if (predicate(lastScrollback)) return lastScrollback;
    await Bun.sleep(25);
  }
  throw new Error(
    `timed out waiting for ${description}.\nLast scrollback:\n${lastScrollback}`,
  );
}

function lifecycleStage(): LifecycleStage {
  const value = process.env.FX_LIFECYCLE_STAGE ?? "corrected";
  if (
    value !== "baseline-silent" &&
    value !== "fatal-reported" &&
    value !== "correlation-corrected" &&
    value !== "corrected"
  ) {
    throw new Error(`invalid FX_LIFECYCLE_STAGE: ${JSON.stringify(value)}`);
  }
  return value;
}

function createArtifactRoot(): string {
  const configured = process.env.FX_LIFECYCLE_ARTIFACT_DIR;
  if (configured) {
    mkdirSync(configured, { recursive: true });
    preserveArtifacts = true;
    artifactRoot = realpathSync(configured);
  } else {
    artifactRoot = realpathSync(
      mkdtempSync(join(tmpdir(), "fx-streamed-tool-lifecycle-artifacts-")),
    );
  }
  return artifactRoot;
}

function writeLifecycleWrapper(
  artifacts: string,
  invocation: "interactive" | "invalid-added-root" = "interactive",
): string {
  const wrapperPath = join(artifacts, "run-fixture.sh");
  const fxCommand = invocation === "invalid-added-root"
    ? '"$fx_bin" --add-dir "$FX_INVALID_ADDED_ROOT"'
    : '"$fx_bin"';
  writeFileSync(
    wrapperPath,
    `#!/bin/sh
set -u

artifact_dir="\${FX_LIFECYCLE_ARTIFACT_DIR:?}"
fx_bin="\${FX_TEST_BIN:?}"

write_atomic() {
  name="$1"
  value="$2"
  target="$artifact_dir/$name"
  printf '%s\\n' "$value" > "$target.$$.tmp"
  /bin/mv "$target.$$.tmp" "$target"
}

write_atomic "wrapper.pid" "$$"
write_atomic "stty.before" "$(/bin/stty -g)"
: > "$artifact_dir/stderr.log"

${fxCommand} 2>"$artifact_dir/stderr.log"
child_status=$?

write_atomic "child.status" "$child_status"
write_atomic "stty.after" "$(/bin/stty -g)"
: > "$artifact_dir/done.tmp"
/bin/mv "$artifact_dir/done.tmp" "$artifact_dir/done"

while [ ! -e "$artifact_dir/release" ]; do
  /bin/sleep 0.05
done

write_atomic "wrapper.status" "0"
`,
  );
  chmodSync(wrapperPath, 0o700);
  return wrapperPath;
}

test("generated lifecycle wrapper uses POSIX sh syntax", () => {
  const artifacts = createArtifactRoot();
  const wrapperPath = writeLifecycleWrapper(artifacts);
  const wrapper = readFileSync(wrapperPath, "utf8");

  expect(wrapperPath.endsWith("run-fixture.sh")).toBe(true);
  expect(wrapper.startsWith("#!/bin/sh\n")).toBe(true);
  execFileSync("/bin/sh", ["-n", wrapperPath]);
});

function normalizedPaneText(pane: string): string {
  return withoutEscapes(pane)
    .replace(/\s+/g, " ")
    .trim();
}

test("normalizedPaneText leaves no byte of ESC 7, ESC ( B, or a CSI with an intermediate byte", () => {
  expect(normalizedPaneText(`pa01\x1b7pa02\x1b(Bpa03\x1b[2 qpa04\n  pa05`)).toBe("pa01pa02pa03pa04 pa05");
});

function countOccurrences(value: string, needle: string): number {
  if (needle.length === 0) throw new Error("needle must not be empty");
  return value.split(needle).length - 1;
}

function writeDelayedMcpFixture(
  fixtureRoot: string,
  home: string,
  delayMs: number,
) {
  const scriptPath = join(fixtureRoot, "mcp-delayed-fixture.js");
  const callStartedPath = join(fixtureRoot, "mcp-call-started.json");
  writeFileSync(
    scriptPath,
    `const { appendFileSync } = require("node:fs");
let buffer = Buffer.alloc(0);

function send(message) {
  process.stdout.write(JSON.stringify(message) + "\\n");
}

function handle(message) {
  if (message.method === "server/discover") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      error: { code: -32601, message: "Method not found" },
    });
    return;
  }
  if (message.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        protocolVersion: "2025-03-26",
        capabilities: { tools: {} },
        serverInfo: { name: "fixture", version: "1.0.0" },
      },
    });
    return;
  }
  if (message.method === "tools/list") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        tools: [{
          name: "echo",
          description: "Delayed echo fixture",
          inputSchema: {
            type: "object",
            properties: { text: { type: "string" } },
            required: ["text"],
          },
        }],
      },
    });
    return;
  }
  if (message.method === "tools/call") {
    appendFileSync(
      process.env.FX_MCP_CALL_STARTED,
      JSON.stringify({
        id: message.id,
        timestamp_ms: Date.now(),
        arguments: message.params.arguments,
      }) + "\\n",
    );
    setTimeout(() => send({
      jsonrpc: "2.0",
      id: message.id,
      result: { content: [{ type: "text", text: "MCP_DELAY_DONE" }] },
    }), ${delayMs});
  }
}

process.stdin.on("data", (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const lineEnd = buffer.indexOf("\\n");
    if (lineEnd < 0) return;
    const line = buffer.subarray(0, lineEnd).toString("utf8").replace(/\\r+$/, "");
    buffer = buffer.subarray(lineEnd + 1);
    if (line.length > 0) handle(JSON.parse(line));
  }
});
`,
  );
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command: [process.execPath, scriptPath],
          enabled: true,
          environment: {
            FX_MCP_CALL_STARTED: callStartedPath,
          },
        },
      },
    }),
  );
  return { callStartedPath };
}

function readDelayedMcpCalls(path: string): Array<{ arguments: unknown }> {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as { arguments: unknown });
}

function assertTurnRowFramesShowSubmittedPrompt(
  framesRoot: string,
  submittedPrompt: string,
) {
  const frameDir = join(framesRoot, "frames");
  const frameNames = readdirSync(frameDir)
    .filter((name) => name.endsWith(".grid.txt"))
    .sort();
  let turnRowFrameCount = 0;

  for (const frameName of frameNames) {
    const frame = readFileSync(join(frameDir, frameName), "utf8");
    const rows = frame.split(/\r?\n/);
    const turnRow = rows.findIndex((row) => row.includes("Working"));
    if (turnRow < 0) continue;
    turnRowFrameCount += 1;

    const submittedPromptVisible = rows.some((row, rowIndex) =>
      rowIndex < turnRow && row.includes(submittedPrompt)
    );
    if (!submittedPromptVisible) {
      throw new Error(
        `${frameName} shows Working before submitted prompt card:\n${frame}`,
      );
    }
  }

  expect(turnRowFrameCount).toBeGreaterThan(0);
}

async function assertFirstPaintAfterEnterShowsSubmittedPrompt(
  tapePath: string,
  submittedPrompt: string,
) {
  const frames = await readWholeTape(tapePath, TIMEOUT);
  const enterIndex = findEnterAfterSubmittedPrompt(frames, submittedPrompt);

  const firstPaint = firstPaintAfter(frames, enterIndex);
  expect(firstPaint).not.toBeNull();
  expect(firstPaint!.bytes.includes(Buffer.from(submittedPrompt))).toBe(true);
}

// Runs `fx replay` on a tape and returns its output. When the replay fails,
// the error names its exit status, signal, and stderr, and carries the tape,
// so a CI log alone can reproduce it. The tape is read after the failure, so
// it can hold frames the live session wrote after the replay read it.
function replayTape(tapePath: string, args: readonly string[]): string {
  const result = spawnFxSync(["replay", tapePath, ...args], { encoding: "utf8" });
  if (!result.error && result.status === 0) return result.stdout;
  const tape = readFileSync(tapePath);
  const logged = tape.subarray(0, FAILED_REPLAY_TAPE_BYTES);
  throw new Error(
    `fx replay ${args.join(" ")} failed: status ${result.status}, signal ${result.signal}, ` +
      `spawn error ${result.error?.message ?? "none"}\n` +
      `stderr:\n${result.stderr}\n` +
      `tape (${tape.length} bytes, first ${logged.length} as base64):\n${logged.toString("base64")}`,
  );
}

function submittedPromptInputFrames(
  frames: ReturnType<typeof readTapeFrames>,
  submittedPrompt: string,
): { promptInputIndex: number; enterIndex: number } {
  const promptInputIndex = frames.findIndex((frame) =>
    frame.kind === 2 && frame.payload.includes(Buffer.from(submittedPrompt))
  );
  const enterIndex = frames.findIndex((frame, index) =>
    index > promptInputIndex &&
    frame.kind === 2 &&
    frame.payload.equals(Buffer.from("\r"))
  );
  return { promptInputIndex, enterIndex };
}

function findEnterAfterSubmittedPrompt(
  frames: ReturnType<typeof readTapeFrames>,
  submittedPrompt: string,
): number {
  const { promptInputIndex, enterIndex } = submittedPromptInputFrames(frames, submittedPrompt);
  expect(promptInputIndex).toBeGreaterThanOrEqual(0);
  expect(enterIndex).toBeGreaterThan(promptInputIndex);
  return enterIndex;
}

// The tape once it holds the Enter that submitted `submittedPrompt` and the
// whole first frame after it: fx can read the Enter after the test sends it,
// it records output just after it writes it, and the terminal can take one
// frame in two writes. fx is still writing the tape, so a last frame cut
// short is left out, as `fx replay` does.
async function waitForTapePaintAfterEnter(
  tapePath: string,
  submittedPrompt: string,
): Promise<ReturnType<typeof readTapeFrames>> {
  let frames: ReturnType<typeof readTapeFrames> = [];
  await waitForCondition(() => {
    frames = readTapeFrames(tapePath, { ignoreTruncatedTail: true });
    const { promptInputIndex, enterIndex } = submittedPromptInputFrames(frames, submittedPrompt);
    return promptInputIndex >= 0 && enterIndex > promptInputIndex &&
      firstPaintAfter(frames, enterIndex) !== null;
  }, "tape paint after the Enter that submitted the prompt");
  return frames;
}

async function assertSubmittedPromptRowStaysStableAfterEnter(
  tapePath: string,
  framesRoot: string,
  submittedPrompt: string,
) {
  const frames = await readWholeTape(tapePath, TIMEOUT);
  const enterIndex = findEnterAfterSubmittedPrompt(frames, submittedPrompt);
  const firstPaint = firstPaintAfter(frames, enterIndex);
  expect(firstPaint).not.toBeNull();
  const gridDir = join(framesRoot, "frames");
  const frameNames = readdirSync(gridDir)
    .filter((name) => name.endsWith(".grid.txt"))
    .sort();
  const firstGrid = readFileSync(
    join(gridDir, `${String(firstPaint!.last.index).padStart(4, "0")}.grid.txt`),
    "utf8",
  );
  const turnGrid = frameNames
    .filter((name) => Number.parseInt(name, 10) > firstPaint!.last.index)
    .map((name) => readFileSync(join(gridDir, name), "utf8"))
    .find((grid) => grid.includes("Working"));
  expect(turnGrid).toBeDefined();

  const promptRow = (grid: string) => {
    const row = grid.split(/\r?\n/).findIndex((line) =>
      line.includes(submittedPrompt)
    );
    expect(row).toBeGreaterThanOrEqual(0);
    return row;
  };
  expect(promptRow(turnGrid!)).toBe(
    promptRow(firstGrid),
  );
}

function hasBareRunningRow(value: string): boolean {
  return value.split(/\r?\n/).some((line) => line.trim() === "● Running");
}

function readTrimmed(path: string): string {
  return readFileSync(path, "utf8").trim();
}

async function waitForOnlyChildPid(
  parentPid: number,
  timeoutMs = TIMEOUT,
): Promise<number> {
  const started = Date.now();
  let stablePid: number | null = null;
  let stableCount = 0;
  while (Date.now() - started < timeoutMs) {
    let output = "";
    try {
      output = execFileSync("pgrep", ["-P", String(parentPid)], {
        encoding: "utf8",
        timeout: 10_000,
      }).trim();
    } catch (error) {
      // pgrep exits 1 for no child; any other failure throws.
      rethrowUnlessNothingFound(error, `pgrep -P ${parentPid}`);
    }
    const pids = output
      .split(/\s+/)
      .filter(Boolean)
      .map((value) => Number.parseInt(value, 10))
      .filter(Number.isInteger);
    if (pids.length === 1) {
      if (pids[0] === stablePid) {
        stableCount += 1;
      } else {
        stablePid = pids[0];
        stableCount = 1;
      }
      if (stableCount >= 2) return pids[0];
    } else {
      stablePid = null;
      stableCount = 0;
    }
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for one child of wrapper ${parentPid}`);
}

async function waitForPaneOrDone(
  activeSession: TmuxSession,
  pattern: string,
  donePath: string,
  timeoutMs = TIMEOUT,
): Promise<{ matched: boolean; pane: string }> {
  const started = Date.now();
  let pane = "";
  while (Date.now() - started < timeoutMs) {
    pane = await activeSession.capturePane();
    if (pane.includes(pattern)) return { matched: true, pane };
    if (existsSync(donePath)) return { matched: false, pane };
    await Bun.sleep(25);
  }
  throw new Error(
    `timed out waiting for ${JSON.stringify(pattern)} or ${donePath}\n${pane}`,
  );
}

function countTraceEvent(trace: string, event: string, callId?: string): number {
  return trace.split("\n").filter((line) =>
    line.includes(`event=${event}`) &&
    (callId === undefined || line.includes(`call_id=${callId}`))
  ).length;
}

function collectToolResultIds(value: unknown, result: string[] = []): string[] {
  if (Array.isArray(value)) {
    for (const item of value) collectToolResultIds(item, result);
    return result;
  }
  if (value === null || typeof value !== "object") return result;

  const record = value as Record<string, unknown>;
  if (record.type === "tool-result" && typeof record.toolCallId === "string") {
    result.push(record.toolCallId);
  }
  for (const nested of Object.values(record)) {
    collectToolResultIds(nested, result);
  }
  return result;
}

function collectTypedToolResults(value: unknown): Array<{
  toolCallId: string;
  toolName: string;
  outputType: string;
}> {
  const results: Array<{
    toolCallId: string;
    toolName: string;
    outputType: string;
  }> = [];

  function visit(candidate: unknown) {
    if (Array.isArray(candidate)) {
      for (const item of candidate) visit(item);
      return;
    }
    if (candidate === null || typeof candidate !== "object") return;

    const record = candidate as Record<string, unknown>;
    if (record.type === "tool-result") {
      const output =
        record.output !== null && typeof record.output === "object"
          ? (record.output as Record<string, unknown>)
          : {};
      if (
        typeof record.toolCallId === "string" &&
        typeof record.toolName === "string" &&
        typeof output.type === "string"
      ) {
        results.push({
          toolCallId: record.toolCallId,
          toolName: record.toolName,
          outputType: output.type,
        });
      }
    }
    for (const nested of Object.values(record)) visit(nested);
  }

  visit(value);
  return results;
}

async function runCanonicalLifecycleFixture(
  stage: LifecycleStage,
  traceStderr = false,
) {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-gateway-ordering-")));
  const home = join(root, "home");
  const workspacePath = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspacePath, { recursive: true });
  const workspace = realpathSync(workspacePath);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      permission_mode: "ask",
      permission: {
        read: {
          "*": "ask",
        },
        grep: {
          "*": "ask",
        },
      },
    }),
  );
  writeFileSync(join(workspace, CANONICAL_READ_PATH), "alpha fixture\n");
  writeFileSync(
    join(workspace, "beta.txt"),
    `first line\n${CANONICAL_GREP_PATTERN}\nlast line\n`,
  );

  const artifacts = createArtifactRoot();
  const donePath = join(artifacts, "done");
  const releasePath = join(artifacts, "release");
  const tracePath = join(artifacts, "trace.log");
  const wrapperPath = writeLifecycleWrapper(artifacts);
  writeFileSync(join(artifacts, "canonical.sse"), CANONICAL_A_B_SSE);
  writeFileSync(
    join(artifacts, "fixture.sha256"),
    `${createHash("sha256").update(CANONICAL_A_B_SSE).digest("hex")}\n`,
  );

  const queuedGateway = startFakeGateway([
    new Response(CANONICAL_A_B_SSE, {
      headers: { "content-type": "text/event-stream" },
    }),
    fakeGatewayFinalText(CANONICAL_FINAL_TEXT),
  ]);
  gateway = queuedGateway;

  session = await TmuxSession.create({
    cmd: wrapperPath,
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-streamed-tool-lifecycle-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
      FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
      FX_MODEL: MODEL,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: undefined,
      FX_TRACE_STDERR: traceStderr ? "1" : undefined,
      FX_TEST_BIN: FX_BIN,
      FX_LIFECYCLE_ARTIFACT_DIR: artifacts,
    },
  });

  await session.waitForComposer(TIMEOUT);
  await waitForPath(join(artifacts, "wrapper.pid"), TIMEOUT);
  const wrapperPid = Number.parseInt(
    readTrimmed(join(artifacts, "wrapper.pid")),
    10,
  );
  const childPid = await waitForOnlyChildPid(wrapperPid);
  writeFileSync(join(artifacts, "child.pid"), `${childPid}\n`);
  await session.sendText("Inspect both canonical fixtures.");

  let reachedFinal = false;
  let helpVisible = false;
  let requestCountAfterHelp: number | null = null;
  if (stage === "correlation-corrected" || stage === "corrected") {
    let approval = await session.waitForPane(
      (pane) =>
        pane.includes(APPROVAL_PROMPT) &&
        pane.includes(`read_file ${CANONICAL_READ_PATH}`),
      TIMEOUT,
    );
    if (!approval.includes(APPROVAL_PROMPT)) {
      throw new Error("read_file approval prompt did not render");
    }
    await session.sendKeys("Enter");

    approval = await session.waitForPane(
      (pane) =>
        pane.includes(APPROVAL_PROMPT) &&
        pane.includes(`grep_files ${CANONICAL_GREP_PATTERN}`),
      TIMEOUT,
    );
    if (!approval.includes(APPROVAL_PROMPT)) {
      throw new Error("grep_files approval prompt did not render");
    }
    await session.sendKeys("Enter");

    const settled = await waitForPaneOrDone(
      session,
      CANONICAL_FINAL_TEXT,
      donePath,
    );
    reachedFinal = settled.matched;
    if (reachedFinal) {
      await session.sendText("/help");
      const help = await waitForPaneOrDone(session, `Commands ${HELP_COMMAND_COUNT}`, donePath);
      helpVisible = help.matched;
      requestCountAfterHelp = queuedGateway.requests.length;
      if (helpVisible) {
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("Enter Insert"), TIMEOUT);
        await session.sendText("/quit");
      }
    }
  }

  await waitForPath(donePath, TIMEOUT);
  const pane = await session.capturePane();
  const childStatus = Number.parseInt(
    readTrimmed(join(artifacts, "child.status")),
    10,
  );
  const sttyBefore = readTrimmed(join(artifacts, "stty.before"));
  const sttyAfter = readTrimmed(join(artifacts, "stty.after"));
  const stderr = readFileSync(join(artifacts, "stderr.log"), "utf8");
  const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
  const parsedRequests = queuedGateway.requests.map(({ body }) => JSON.parse(body));
  const wrapperAliveAtCapture = session.isAlive() && session.isPaneAlive();
  const childAliveAtCapture = isProcessAlive(childPid);

  writeFileSync(join(artifacts, "pane.txt"), pane);
  writeFileSync(
    join(artifacts, "requests.json"),
    `${JSON.stringify(parsedRequests, null, 2)}\n`,
  );

  writeFileSync(releasePath, "");
  await session.waitForSessionEnd(TIMEOUT);
  session = null;
  const wrapperStatus = Number.parseInt(
    readTrimmed(join(artifacts, "wrapper.status")),
    10,
  );
  const fixtureSha256 = readTrimmed(join(artifacts, "fixture.sha256"));
  const observation = {
    stage,
    traceStderr,
    fixtureSha256,
    pane,
    stderr,
    trace,
    parsedRequests,
    requestCount: queuedGateway.requests.length,
    requestCountAfterHelp,
    reachedFinal,
    helpVisible,
    childPid,
    wrapperPid,
    childStatus,
    childAliveAtCapture,
    wrapperAliveAtCapture,
    wrapperStatus,
    sttyBefore,
    sttyAfter,
  };
  writeFileSync(
    join(artifacts, "manifest.json"),
    `${JSON.stringify(
      {
        stage,
        traceStderr,
        fixtureSha256,
        requestCount: observation.requestCount,
        requestCountAfterHelp,
        reachedFinal,
        helpVisible,
        childPid,
        wrapperPid,
        childStatus,
        childAliveAtCapture,
        wrapperAliveAtCapture,
        wrapperStatus,
        sttyBefore,
        sttyAfter,
        stderrBytes: Buffer.byteLength(stderr),
        traceBytes: Buffer.byteLength(trace),
        paneBytes: Buffer.byteLength(pane),
        done: existsSync(donePath),
      },
      null,
      2,
    )}\n`,
  );
  return observation;
}

async function launchRouteRecoveryTui(
  prefix: string,
  responses: FakeGatewayResponse[],
  options: {
    model?: string;
    models?: FakeGatewayOptions["models"];
    settings?: Record<string, unknown>;
    cmd?: string;
    /// Trace scopes fx writes to the returned `tracePath`.
    traceScopes?: string;
    width?: number;
    height?: number;
    remainOnExit?: boolean;
  } = {},
) {
  root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspacePath = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  const tracePath = join(root, "trace.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspacePath, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(options.settings ?? {}));
  const workspace = realpathSync(workspacePath);
  const model = options.model ?? MODEL;

  const queuedGateway = startFakeGateway(responses, {
    models: options.models ?? [{ id: model, type: "language", tags: ["tool-use"] }],
  });
  gateway = queuedGateway;

  session = await TmuxSession.create({
    cmd: options.cmd,
    cwd: workspace,
    width: options.width ?? 72,
    height: options.height ?? 24,
    remainOnExit: options.remainOnExit,
    minimumHistoryLines: 200,
    stderrPath,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-route-recovery-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: "auto",
      FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
      FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: model,
      ...(options.traceScopes ? { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: options.traceScopes } : {}),
    },
  });
  await session.waitForComposer(TIMEOUT);
  return { queuedGateway, stderrPath, tracePath };
}

type HeldRead = { started: boolean; heartbeats: number; release?: () => void };

/// A read_file call whose arguments stop at `held` until the test calls
/// `state.release`, which sends `rest` and closes the stream. While it holds,
/// it sends a `: hold` comment every 50 ms and counts it in
/// `state.heartbeats`, so a test can look at the screen once per heartbeat.
function heldReadResponse(
  state: HeldRead,
  id: string,
  held: string,
  rest: (send: (event: object) => void) => void,
): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        const send = (event: object) =>
          controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
        send({ type: "tool-input-start", id, toolName: "read_file" });
        send({ type: "tool-input-delta", id, delta: held });
        // The stream holds here, as a slow model's would.
        timer = setInterval(() => {
          controller.enqueue(encoder.encode(": hold\n\n"));
          state.heartbeats += 1;
        }, 50);
        state.started = true;
        state.release = () => {
          clearInterval(timer);
          rest(send);
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        };
      },
      cancel() {
        clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

/// The cursor's visibility after the last paint that drew `draft`: the last
/// `ESC[?25h` or `ESC[?25l` from that draw to the next paint's start, or null
/// when no paint drew it. It reads `text`, fx's stdout writes joined, one
/// character for each byte, so a draft or a marker that two writes split reads
/// whole.
function cursorAfterLastDraw(text: string, draft: string): "h" | "l" | null {
  const drawn = text.lastIndexOf(Buffer.from(draft, "utf8").toString("binary"));
  if (drawn < 0) return null;
  const nextPaint = text.indexOf("\x1b[?2026h", drawn);
  const shown = [...text.slice(drawn, nextPaint < 0 ? text.length : nextPaint).matchAll(/\x1b\[\?25([hl])/g)];
  return (shown.at(-1)?.[1] as "h" | "l" | undefined) ?? null;
}

test("the cursor check after a typed draft reads a paint that two writes split", () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-draft-cursor-joined-"));
  try {
    const draw = (cursor: "h" | "l") => `\x1b[?2026h\x1b[?25l┃ my draft\x1b[?2026l\x1b[?25${cursor}`;
    // A later paint that draws no draft hides the cursor; it does not count.
    const later = { kind: 1, payload: "\x1b[?2026h\x1b[?25lWorking\x1b[?2026l" };
    for (const cursor of ["h", "l"] as const) {
      const paint = Buffer.from(draw(cursor), "utf8").toString("binary");
      for (let cut = 1; cut < paint.length; cut += 1) {
        const tapePath = join(dir, `${cursor}-${cut}.fxtape`);
        writeFileSync(tapePath, tapeBytes([{ kind: 1, payload: paint.slice(0, cut) }, { kind: 1, payload: paint.slice(cut) }, later]));
        expect({ cut, cursor: cursorAfterLastDraw(joinStdout(readTapeFrames(tapePath)).text, "my draft") }).toEqual({ cut, cursor });
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// A paint that the terminal takes in two writes shows only its start in the
// first write after an Enter: a check of that write alone would miss a text in
// the rest, and a check that a text is absent would pass.
test("the first paint after Enter is read across the writes that split it", () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-first-paint-joined-"));
  try {
    const read = (name: string, frames: { kind: number; payload: string }[]) => {
      const tapePath = join(dir, `${name}.fxtape`);
      writeFileSync(tapePath, tapeBytes(frames));
      return readTapeFrames(tapePath);
    };
    const enter = { kind: 2, payload: "\r" };
    const paint = Buffer.from("\x1b[?2026h\x1b[?25l┃ SUBMITTED\r\n● Thinking\x1b[?2026l\x1b[?25h", "utf8").toString("binary");
    // The first paint stops at its FRAME_END, before the cursor is shown.
    const frameEnd = paint.indexOf(FRAME_END) + FRAME_END.length;
    const painted = paint.slice(0, frameEnd);
    const later = { kind: 1, payload: "\x1b[?2026h\x1b[?25lWorking\x1b[?2026l" };
    const firstWriteMissed: number[] = [];
    for (let cut = 1; cut < paint.length; cut += 1) {
      const frames = read(`split-${cut}`, [enter, { kind: 1, payload: paint.slice(0, cut) }, { kind: 1, payload: paint.slice(cut) }, later]);
      const first = firstPaintAfter(frames, 0);
      expect({ cut, bytes: first?.bytes.toString("binary"), last: first?.last.index }).toEqual({ cut, bytes: painted, last: frames[cut < frameEnd ? 2 : 1]!.index });
      const firstWrite = frames.slice(1).find((frame) => frame.kind === 1)!.payload;
      if (!firstWrite.includes("SUBMITTED") || !firstWrite.includes("Thinking")) firstWriteMissed.push(cut);
    }
    // The old read missed the prompt or "Thinking" at every cut before the
    // end of "Thinking".
    const thinkingEnd = paint.indexOf("Thinking") + "Thinking".length;
    expect(firstWriteMissed).toEqual(Array.from({ length: thinkingEnd - 1 }, (_, index) => index + 1));

    // The rest of a frame begun before the Enter is not the first paint after it.
    const before = "\x1b[?2026h\x1b[?25l> SUBMITTED draft\x1b[?2026l";
    for (let cut = 1; cut < before.length; cut += 1) {
      const frames = read(`before-${cut}`, [{ kind: 1, payload: before.slice(0, cut) }, enter, { kind: 1, payload: before.slice(cut) }, { kind: 1, payload: paint }]);
      const first = firstPaintAfter(frames, 1);
      expect({ cut, bytes: first?.bytes.toString("binary"), last: first?.last.index }).toEqual({ cut, bytes: painted, last: frames[3]!.index });
    }

    // A frame that has not ended is no paint yet.
    expect(firstPaintAfter(read("unfinished", [enter, { kind: 1, payload: paint.slice(0, frameEnd - 1) }]), 0)).toBeNull();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe.skipIf(!tmuxAvailable())("TUI gateway stream lifecycle", () => {
  test("autonomous retry settles a streamed tool start and permits a later prompt", async () => {
    const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
      "fx-tui-retry-settlement-",
      [
        () => new Response(
          'data: {"type":"tool-input-start","id":"interrupted-read","toolName":"read_file"}\n\n' +
          'data: {"type":"tool-input-delta","id":"interrupted-read","delta":"{\\"path\\":\\"notes"}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        ),
        ...Array.from({ length: 9 }, () => () => retryAfterUnavailable(1)),
        () => fakeGatewayFinalText("AFTER_NETWORK_RECOVERY"),
        () => fakeGatewayFinalText("LATER_PROMPT_OK"),
      ],
    );
    await session!.sendText("Read the notes and continue after a connection failure.");
    // No pause: the interrupted stream and the nine 503s recover on their own.
    await session!.waitForReplyAndTurnEnd("AFTER_NETWORK_RECOVERY", TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(11);
    const scrollback = await session!.captureFullScrollback();
    expect(scrollback).toContain("Connection interrupted before");
    expect(scrollback).not.toContain("UnknownToolLifecycleIdentity");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session!.sendText("Confirm a later prompt is still usable.");
    await session!.waitForReplyAndTurnEnd("LATER_PROMPT_OK", TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(12);
    await session!.sendText("/quit");
    expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  // An attempt that streamed a tool call and failed runs none of its calls, so the turn leaves the tools phase
  // before it waits to send the request again: a steer during the wait joins the resend in place, and a steer during
  // the resend's reply cuts that reply short.
  test("a steer during the wait after a failed tool-call attempt joins the resend, and a steer during the resend cuts it short", async () => {
    const waitSteer = "STEER_DURING_RETRY_WAIT";
    const replySteer = "STEER_DURING_RESEND_REPLY";
    let release!: () => void;
    const released = new Promise<void>((resolve) => { release = resolve; });
    const encoder = new TextEncoder();
    const { queuedGateway, stderrPath, tracePath } = await launchRouteRecoveryTui("fx-tui-retry-steer-", [
      () => new Response(
        'data: {"type":"tool-input-start","id":"lost-read","toolName":"read_file"}\n\n' +
        'data: {"type":"tool-input-delta","id":"lost-read","delta":"{\\"path\\":\\"notes"}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      ),
      () => retryAfterUnavailable(4),
      () => new Response(new ReadableStream({
        async start(controller) {
          controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "resend", delta: "RESEND_STREAMING\n" })}\n\n`));
          await released;
          // fx cut this reply short and closed the stream already.
          try { controller.close(); } catch {}
        },
      }), { headers: { "content-type": "text/event-stream" } }),
      () => fakeGatewayFinalText("RESEND_STEERED_DONE"),
    ], { traceScopes: "agent,worker" });
    const traced = (event: string) => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(`event=${event}`);
    try {
      await session!.sendText("Read the notes.");
      // The wait after the 503, not the one after the cut-off stream.
      await session!.waitForText(/· in \ds \(try 3\)/, TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(2);
      await session!.sendText(waitSteer);
      // The steer joins the request during its wait, and the module keeps the provider's wait.
      await waitForCondition(() => traced("steering_joined_retry_wait"), "the steer joining the wait");
      await waitForCondition(() => queuedGateway.requests.length === 3, "the resend with the steer");
      expect(queuedGateway.requests[2]!.body).toContain("<user_steering>");
      expect(queuedGateway.requests[2]!.body).toContain(waitSteer);

      await session!.waitForText("RESEND_STREAMING", TIMEOUT);
      await session!.sendText(replySteer);
      await session!.waitForReplyAndTurnEnd("RESEND_STEERED_DONE", TIMEOUT);
    } finally {
      release();
    }
    expect(queuedGateway.requests).toHaveLength(4);
    expect(queuedGateway.requests[3]!.body).toContain("<user_steering>");
    expect(queuedGateway.requests[3]!.body).toContain(replySteer);
    expect(traced("steering_deferred_to_next_turn")).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 3);

  test("a reply whose limit ran out before a cut-off tool call is asked for again in smaller steps and the turn finishes", async () => {
    const sentinel = "cut-call-ran.txt";
    const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
      "fx-tui-length-resend-",
      [
        () => fakeGatewaySse([
          { type: "reasoning-start", id: "spent" },
          { type: "reasoning-delta", id: "spent", delta: "thinking until the limit runs out" },
          { type: "reasoning-end", id: "spent" },
          { type: "tool-input-start", id: "cut_call", toolName: "shell" },
          {
            type: "tool-call",
            toolCallId: "cut_call",
            toolName: "shell",
            input: { request: { action: "run", command: `printf ran > ${sentinel}` } },
          },
          { type: "finish", finishReason: { unified: "length", raw: "length" } },
        ]),
        () => fakeGatewayFinalText("AFTER_LENGTH_RESEND"),
        () => fakeGatewayFinalText("LATER_PROMPT_OK"),
      ],
      {
        models: [{
          id: MODEL,
          type: "language",
          tags: ["tool-use", "reasoning"],
          context_window: 1_050_000,
          max_tokens: 128_000,
          reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
        }],
      },
    );
    await session!.sendText("Write the versioned test file.");
    await session!.waitForReplyAndTurnEnd("AFTER_LENGTH_RESEND", TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(2);
    expect(JSON.parse(queuedGateway.requests[0]!.body).reasoning).toBeUndefined();
    expect(JSON.parse(queuedGateway.requests[1]!.body).reasoning).toBeUndefined();
    expect(existsSync(join(root!, "workspace", sentinel))).toBe(false);
    const scrollback = await session!.captureFullScrollback();
    // The notice wraps at the pane's width.
    const normalizedScrollback = scrollback.replace(/\s+/g, " ");
    expect(normalizedScrollback).toContain("Asking the model to do it in smaller steps.");
    expect(normalizedScrollback).not.toContain("low effort");
    expect(scrollback).not.toContain("did not run them");
    expect(scrollback).not.toContain("The response hit the provider's length limit and may be incomplete.");
    expect(scrollback).not.toContain("UnknownToolLifecycleIdentity");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session!.sendText("Confirm a later prompt is still usable.");
    await session!.waitForReplyAndTurnEnd("LATER_PROMPT_OK", TIMEOUT);
    await session!.waitForStableComposer(TIMEOUT);
    // The later prompt keeps the selected effort.
    expect(queuedGateway.requests).toHaveLength(3);
    expect(JSON.parse(queuedGateway.requests[2]!.body).reasoning).toBeUndefined();
    await session!.sendText("/quit");
    expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  // The text before a cut tool start keeps a row of its own ahead of any cut
  // tool row, and the output-limit notice starts its own row after them.
  for (const { name, prompt, text, row, toolName, hasToolRow } of [
    {
      name: "a short preamble that waited for the language check",
      prompt: "Please write a short note about the weather today in plain English.",
      text: "OK.",
      row: "OK.",
      toolName: "write_file",
      hasToolRow: true,
    },
    {
      name: "a short line that waited for the language check and could start a heading",
      prompt: "Please write a short note about the weather today in plain English.",
      text: "Plan:\n",
      row: "Plan:",
      toolName: "write_file",
      hasToolRow: true,
    },
    {
      name: "a short preamble that waited for the language check before an unknown tool",
      prompt: "Please write a short note about the weather today in plain English.",
      text: "OK.",
      row: "OK.",
      toolName: "echo_from_server",
      hasToolRow: false,
    },
    {
      name: "text before the start of a tool fx does not know",
      prompt: "Call the echo tool.",
      text: "Calling the echo tool now.",
      row: "Calling the echo tool now.",
      toolName: "echo_from_server",
      hasToolRow: false,
    },
  ]) {
    test(`${name} shows on its own row before the notice of a cut tool start`, async () => {
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-cut-notice-row-",
        [
          () => fakeGatewaySse([
            { type: "text-delta", id: "pre", delta: text },
            { type: "tool-input-start", id: "cut_call", toolName },
            { type: "tool-input-delta", id: "cut_call", delta: '{"path":"numbers.txt","content":"1' },
            { type: "finish", finishReason: { unified: "length", raw: "MAX_TOKENS" } },
          ]),
          () => fakeGatewayFinalText("AFTER_CUT_NOTICE"),
        ],
      );
      await session!.sendText(prompt);
      await session!.waitForReplyAndTurnEnd("AFTER_CUT_NOTICE", TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(2);
      const rows = (await session!.captureFullScrollback()).split("\n").map((row) => row.trim());
      const textRow = rows.indexOf(row);
      expect(textRow).toBeGreaterThanOrEqual(0);
      const afterText = rows.slice(textRow + 1).filter((r) => r.length > 0);
      if (hasToolRow) {
        expect(afterText[0]?.startsWith("● Cut off at the output limit")).toBe(true);
        expect(afterText[1]?.startsWith("The reply reached")).toBe(true);
      } else {
        expect(afterText[0]?.startsWith("The reply reached")).toBe(true);
      }
      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    }, TIMEOUT * 2);
  }

  test("/trace names a refusal's words and the cause that ended it without a resend", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-refusal-trace-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    // The provider refuses inside a stream that started with status 200.
    const refusal = fakeGatewaySse([
      { type: "error", error: { code: "cyber_policy", message: CYBER_POLICY_REFUSAL, statusCode: 400 } },
      { type: "finish", finishReason: { unified: "error" } },
    ]);
    const queuedGateway = startFakeGateway([refusal], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateway = queuedGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-refusal-trace-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Review this code.");
    await session.waitForPane((pane) => pane.replace(/\s+/g, " ").includes(`The provider refused the request to ${MODEL}.`), TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(1);

    // The refused prompt comes back to the composer; clear it before the command.
    await session.sendKeys("C-u");
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/trace");
    const report = await waitForNewTraceReport(root);
    const failed = report.all("failed_network_call");
    expect(failed).toHaveLength(1);
    expect(failed[0]!.status).toBe(200);
    expect(failed[0]!.outcome).toBe("provider_failure");
    expect(failed[0]!.failure_cause).toBe("non_retryable");
    expect(String(failed[0]!.gateway_error).startsWith("cyber_policy: This content was flagged for possible cybersecurity risk.")).toBe(true);
    expect(String(failed[0]!.gateway_error)).not.toContain("fake-refusal-trace-key");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("two empty replies that stop for another reason show the stop and its reason instead of Done.", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-empty-other-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    // Gemini's UNEXPECTED_TOOL_CALL arrives as `other`, with no text and no tool call.
    const emptyOther = () => fakeGatewaySse([
      { type: "finish", finishReason: { unified: "other", raw: "UNEXPECTED_TOOL_CALL" } },
    ]);
    const queuedGateway = startFakeGateway(
      [emptyOther(), emptyOther(), fakeGatewayFinalText("LATER_PROMPT_OK")],
      { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] },
    );
    gateway = queuedGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-empty-other-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Move the project and rename it.");
    // The first empty reply shows the same stop line before fx asks the model
    // to continue, so wait for the notice that ends the turn, however it wraps.
    const failedTurn = "The model stopped without a reply (provider reason: UNEXPECTED_TOOL_CALL). Continue with a follow-up prompt if needed.";
    await session.waitForPane((pane) => pane.replace(/\s+/g, " ").includes(failedTurn), TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(2);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("Asking it to continue.");
    expect(scrollback).not.toContain("Done.");
    // The failed turn says what the user can do next.
    expect(scrollback.replace(/\s+/g, " ")).toContain(failedTurn);

    await session.sendText("/trace");
    const report = await waitForNewTraceReport(root);
    expect(report.all("network_call").some((call) =>
      call.stop_reason === "other" && call.provider_stop_reason === "UNEXPECTED_TOOL_CALL")).toBe(true);

    await session.sendText("Confirm a later prompt is still usable.");
    await session.waitForReplyAndTurnEnd("LATER_PROMPT_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(3);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a malformed tool call shows that fx asked the model to try again, then the answer", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-malformed-call-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    writeFileSync(join(workspacePath, "notes.txt"), "malformed call fixture\n");
    const workspace = realpathSync(workspacePath);
    // Gemini ends a reply with MALFORMED_FUNCTION_CALL after a local tool call.
    const queuedGateway = startFakeGateway(
      [
        fakeGatewaySse([
          { type: "tool-input-start", id: "read_malformed", toolName: "read_file" },
          { type: "tool-call", toolCallId: "read_malformed", toolName: "read_file", input: { path: "notes.txt" } },
          { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
        ]),
        fakeGatewaySse([
          { type: "tool-call", toolCallId: "read_again", toolName: "read_file", input: { path: "notes.txt" } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" } },
        ]),
        fakeGatewayFinalText("MALFORMED_RECOVERY_DONE"),
      ],
      { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] },
    );
    gateway = queuedGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-malformed-call-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Read notes.txt.");
    await session.waitForReplyAndTurnEnd("MALFORMED_RECOVERY_DONE", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(3);
    const scrollback = (await session.captureFullScrollback()).replace(/\s+/g, " ");
    expect(scrollback).toContain("GPT sent a broken tool call · asking again");
    expect(scrollback).not.toContain("MALFORMED_FUNCTION_CALL");
    expect(scrollback).not.toContain("model call");
    expect(scrollback).not.toMatch(/· in \d+/);
    expect(scrollback).not.toContain("Tool state needs review");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a Gemini malformed tool call shows the exact single notice, hides the duplicate model call error live and on resume, and keeps MALFORMED_FUNCTION_CALL in /trace", async () => {
    const geminiModel = "google/gemini-4-neon";
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-gemini-malformed-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    const resumedStderr = join(root, "stderr-resumed.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    writeFileSync(join(workspacePath, "notes.txt"), "gemini fixture\n");
    const workspace = realpathSync(workspacePath);
    const queuedGateway = startFakeGateway(
      [
        fakeGatewaySse([
          { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
        ]),
        fakeGatewaySse([
          { type: "tool-call", toolCallId: "read_ok", toolName: "read_file", input: { path: "notes.txt" } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" } },
        ]),
        fakeGatewayFinalText("GEMINI_BROKEN_CALL_OK"),
      ],
      { models: [{ id: geminiModel, type: "language", tags: ["tool-use"] }] },
    );
    gateway = queuedGateway;
    const env = {
      HOME: home,
      TMPDIR: root,
      AI_GATEWAY_API_KEY: "fake-gemini-malformed-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_PERMISSION_MODE: "auto",
      FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
      FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: geminiModel,
    };

    session = await TmuxSession.create({ cwd: workspace, stderrPath, width: 120, height: 40, env });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Read notes.txt.");
    await session.waitForReplyAndTurnEnd("GEMINI_BROKEN_CALL_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    const compact = (await session.captureFullScrollback()).replace(/\s+/g, " ");
    expect(compact).toContain("Gemini sent a broken tool call · asking again");
    expect(compact).not.toContain("MALFORMED_FUNCTION_CALL");
    expect(compact).not.toContain("model call");

    await session.sendKeys("C-o");
    await session.waitForText("esc close", TIMEOUT);
    const fullLive = await session.captureFullScrollback();
    expect(fullLive).not.toContain("provider error");
    expect(fullLive).not.toContain("Error ·");
    await session.sendKeys("Escape");
    await session.waitForComposer(TIMEOUT);

    await session.sendText("/trace");
    const report = await waitForNewTraceReport(root);
    expect(
      report.all("network_call").some((c) => c.stop_reason === "error" && c.provider_stop_reason === "MALFORMED_FUNCTION_CALL"),
    ).toBe(true);
    expect(
      report.all("transcript_entry").some((e) => String(e.text ?? "").includes("✗ model call")),
    ).toBe(false);

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    session = undefined;

    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: workspace,
      stderrPath: resumedStderr,
      width: 120,
      height: 40,
      env,
    });
    await session.waitForText("GEMINI_BROKEN_CALL_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    await session.sendKeys("C-o");
    await session.waitForText("esc close", TIMEOUT);
    const fullResumed = await session.captureFullScrollback();
    expect(fullResumed).not.toContain("provider error");
    expect(fullResumed).not.toContain("Error ·");
    await session.sendKeys("Escape");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a Gemini malformed tool call with a streamed tool start drops its provisional row across retry, 3x, Ctrl+O, resume, and fx ask while keeping a prior real cut", async () => {
    const geminiModel = "google/gemini-4-neon";
    const mkEnv = (home: string, tmp: string, gw: { baseUrl: string; chatUrl: string }) => ({
      HOME: home,
      TMPDIR: tmp,
      AI_GATEWAY_API_KEY: "fake-gemini-malformed-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: "auto",
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: geminiModel,
    });
    const initDir = (prefix: string) => {
      const r = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
      const h = join(r, "home");
      const w = join(r, "workspace");
      mkdirSync(join(h, ".fx"), { recursive: true });
      mkdirSync(w, { recursive: true });
      writeFileSync(join(h, ".fx", "settings.json"), "{}");
      writeFileSync(join(w, "notes.txt"), "gemini fixture\n");
      return { r, h, w: realpathSync(w) };
    };

    // 1. Retry 1 with a held provisional tool_start (already painted before MALFORMED_FUNCTION_CALL).
    {
      const { r, h, w } = initDir("fx-tui-mal-drop-r1-");
      root = r;
      const held = createHeldSseStream();
      held.sendRaw(
        sseData({ type: "tool-input-start", id: "mal_1", toolName: "read_file" }) +
        sseData({ type: "tool-input-delta", id: "mal_1", delta: '{"path":"notes.txt"}' }),
      );
      const gw = startFakeGateway(
        [
          held.response,
          fakeGatewaySse([
            { type: "tool-call", toolCallId: "ok_2", toolName: "read_file", input: { path: "notes.txt" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" } },
          ]),
          fakeGatewayFinalText("DROP_RETRY1_OK"),
        ],
        { models: [{ id: geminiModel, type: "language", tags: ["tool-use"] }] },
      );
      gateway = gw;
      const env = mkEnv(h, r, gw);
      session = await TmuxSession.create({ cwd: w, stderrPath: join(r, "e1.log"), width: 120, height: 30, env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read notes.txt.");
      await session.waitForText("Preparing to read notes.txt", TIMEOUT);
      held.sendRaw(sseData({ type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } }));
      held.close();
      await session.waitForReplyAndTurnEnd("DROP_RETRY1_OK", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      const compact = await session.captureFullScrollback();
      expect(compact).toContain("Gemini sent a broken tool call · asking again");
      expect(compact).not.toContain("Connection interrupted");
      expect(compact).not.toContain("Preparing to read notes.txt");
      expect(compact).not.toContain("Reading notes.txt");
      expect(compact).toContain("Read notes.txt");
      expect(compact).not.toContain("Explored 2 files");

      await session.sendKeys("C-o");
      await session.waitForText("esc close", TIMEOUT);
      const fullLive = await session.captureFullScrollback();
      expect(fullLive).not.toContain("Connection interrupted");
      expect(fullLive).not.toContain("Preparing to read notes.txt");
      expect(fullLive).not.toContain("Error ·");
      await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = undefined;

      session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: w, stderrPath: join(r, "e2.log"), width: 120, height: 30, env });
      await session.waitForText("DROP_RETRY1_OK", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      expect(await session.captureFullScrollback()).not.toContain("Connection interrupted");
      await session.sendKeys("C-o");
      await session.waitForText("esc close", TIMEOUT);
      const fullResumed = await session.captureFullScrollback();
      expect(fullResumed).not.toContain("Connection interrupted");
      expect(fullResumed).not.toContain("Error ·");
      await session.sendKeys("Escape");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = undefined;
      gw.stop();
      gateway = undefined;
      rmSync(r, { recursive: true, force: true });
      root = undefined;
    }

    // 2. 3x malformed in a row with streamed tool_start on each attempt: exact 3x text and no ghost rows.
    {
      const { r, h, w } = initDir("fx-tui-mal-drop-3x-");
      root = r;
      const mal = (id: string) => fakeGatewaySse([
        { type: "tool-input-start", id, toolName: "read_file" },
        { type: "tool-input-delta", id, delta: '{"path":"notes.txt"}' },
        { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
      ]);
      const gw = startFakeGateway([mal("m1"), mal("m2"), mal("m3")], { models: [{ id: geminiModel, type: "language", tags: ["tool-use"] }] });
      gateway = gw;
      const env = mkEnv(h, r, gw);
      session = await TmuxSession.create({ cwd: w, stderrPath: join(r, "e.log"), width: 120, height: 30, env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read notes.txt.");
      await session.waitForText("Gemini sent a broken tool call 3 times in a row. Send a message to try again.", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      const compact3 = await session.captureFullScrollback();
      expect(compact3).not.toContain("Connection interrupted");
      expect(compact3).not.toContain("Preparing to read");
      expect(compact3).not.toContain("Reading notes.txt");
      await session.sendKeys("C-o");
      await session.waitForText("esc close", TIMEOUT);
      const full3 = await session.captureFullScrollback();
      expect(full3).not.toContain("Connection interrupted");
      expect(full3).not.toContain("Error ·");
      await session.sendKeys("Escape");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = undefined;
      gw.stop();
      gateway = undefined;
      rmSync(r, { recursive: true, force: true });
      root = undefined;
    }

    // 3. Real cut on attempt 1 + malformed on attempt 2: keeps cut row, drops malformed row.
    {
      const { r, h, w } = initDir("fx-tui-mal-after-cut-");
      root = r;
      const gw = startFakeGateway(
        [
          () => new Response(
            'data: {"type":"tool-input-start","id":"cut_1","toolName":"read_file"}\n\n' +
            'data: {"type":"tool-input-delta","id":"cut_1","delta":"{\\"path\\":\\"cut.txt\\"}"}\n\n',
            { headers: { "content-type": "text/event-stream" } },
          ),
          fakeGatewaySse([
            { type: "tool-input-start", id: "mal_2", toolName: "read_file" },
            { type: "tool-input-delta", id: "mal_2", delta: '{"path":"mal.txt"}' },
            { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
          ]),
          fakeGatewayFinalText("CUT_THEN_MAL_OK"),
        ],
        { models: [{ id: geminiModel, type: "language", tags: ["tool-use"] }] },
      );
      gateway = gw;
      const env = mkEnv(h, r, gw);
      session = await TmuxSession.create({ cwd: w, stderrPath: join(r, "e.log"), width: 120, height: 30, env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Inspect files.");
      await session.waitForReplyAndTurnEnd("CUT_THEN_MAL_OK", TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Connection interrupted before cut.txt ran");
      expect(scrollback).not.toContain("mal.txt");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = undefined;
      gw.stop();
      gateway = undefined;
      rmSync(r, { recursive: true, force: true });
      root = undefined;
    }

    // 4. fx ask in a TTY drops the provisional malformed row too.
    {
      const { r, h, w } = initDir("fx-tui-mal-drop-ask-");
      root = r;
      const gw = startFakeGateway(
        [
          fakeGatewaySse([
            { type: "tool-input-start", id: "mal_ask_1", toolName: "read_file" },
            { type: "tool-input-delta", id: "mal_ask_1", delta: '{"path":"notes.txt"}' },
            { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
          ]),
          fakeGatewayFinalText("ASK_TTY_DROP_OK"),
        ],
        { models: [{ id: geminiModel, type: "language", tags: ["tool-use"] }] },
      );
      gateway = gw;
      const env = mkEnv(h, r, gw);
      session = await TmuxSession.create({
        cmd: `sh -c ${shellQuote(`${shellQuote(FX_BIN)} ask --no-save "Read notes.txt."; echo __ASK_DONE__; sleep 2`)}`,
        cwd: w,
        stderrPath: join(r, "e.log"),
        width: 120,
        height: 30,
        env,
      });
      await session.waitForText("__ASK_DONE__", TIMEOUT);
      const askScreen = await session.captureFullScrollback();
      expect(askScreen).toContain("Gemini sent a broken tool call · asking again");
      expect(askScreen).toContain("ASK_TTY_DROP_OK");
      expect(askScreen).not.toContain("Connection interrupted");
      expect(askScreen).not.toContain("Preparing to read");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = undefined;
      gw.stop();
      gateway = undefined;
      rmSync(r, { recursive: true, force: true });
      root = undefined;
    }
  }, TIMEOUT * 3);

  test("an ordinary non-malformed provider error still keeps its model call error line in full detail and /trace", async () => {
    const geminiModel = "google/gemini-4-neon";
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-ordinary-provider-err-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    const queuedGateway = startFakeGateway(
      [
        fakeGatewaySse([
          { type: "error", error: { code: "invalid_request_error", message: "bad input" } },
          { type: "finish", finishReason: { unified: "error", raw: "provider_error" } },
        ]),
      ],
      { models: [{ id: geminiModel, type: "language", tags: ["tool-use"] }] },
    );
    gateway = queuedGateway;
    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-ordinary-err-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: geminiModel,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Trigger error.");
    await session.waitForText("bad input", TIMEOUT);
    await session.waitForPane((pane) => pane.includes("invalid_request_error: bad input") && pane.includes("┃ Trigger error."), TIMEOUT);
    await session.sendKeys("C-o");
    await session.waitForText("esc close", TIMEOUT);
    const full = await session.captureFullScrollback();
    expect(full).toContain("provider error");
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("esc close") && pane.includes("┃ Trigger error."), TIMEOUT);
    await session.sendKeys("C-u");
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/trace");
    const report = await waitForNewTraceReport(root);
    expect(
      report.all("transcript_entry").some((e) => String(e.text ?? "").includes("✗ model call: provider error")),
    ).toBe(true);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("trace report explains a rejected image when the model catalog is unavailable", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-trace-catalog-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    const imagePath = join(workspace, "catalog-rejection.png");
    copyFileSync(join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"), imagePath);

    const queuedGateway = startFakeGateway([fakeGatewayFinalText("UNREACHABLE_WITHOUT_IMAGE")], {
      models: new Response("catalog unavailable", { status: 503 }),
    });
    gateway = queuedGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-trace-catalog-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(`/image ${imagePath}`);
    await session.waitForText("attached image: catalog-rejection.png", TIMEOUT);
    await session.sendText("Describe the attached image.");
    await session.waitForText("Unable to verify image support for this model", TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(0);

    // The notice text wraps unpredictably across terminal widths, so wait for
    // the report file itself instead of a pane string.
    await session.sendText("/trace");
    const report = await waitForNewTraceReport(root);
    expect(traceReportNames(root)).toHaveLength(1);

    const catalog = report.one("model_catalog");
    expect(catalog.cache).toMatchObject({ state: "failed" });
    expect(catalog.selected_model).toMatchObject({ model: MODEL, image_input: "unknown" });
    const events = report.all("model_catalog_event").map((event) =>
      `${event.event} ${event.failed ? "failed" : "ok"} ${event.detail ?? ""}`);
    expect(events.some((event) => event.startsWith("load failed outcome=failed"))).toBe(true);
    expect(events.some((event) => event.startsWith(`lookup failed outcome=cache_failed model=${MODEL}`))).toBe(true);
    expect(events.some((event) =>
      event.startsWith(`image_gate failed model=${MODEL} image_support=unknown err=ModelImageCapabilityUnavailable`))).toBe(true);

    const problems = report.problems("model_catalog");
    expect(problems.some((problem) => problem.event === "image_gate" && String(problem.detail).startsWith(`model=${MODEL}`))).toBe(true);
    expect(report.one("problems").count).toBeGreaterThan(0);

    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT);

  test("a retry after the request without its new image was refused too sends the image again and keeps it", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-refused-retry-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    writeFileSync(join(workspace, "pixel.png"), solidPng(4, 4));

    const pngsIn = (body: string) =>
      (JSON.parse(body).prompt as Array<{ content?: unknown }>)
        .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
        .filter((part) => part.type === "file" && part.mediaType === "image/png").length;
    // The provider refuses the turn's second and third requests for a reason
    // that is not the image: with the image, and again without it.
    const refusal = () => new Response(
      JSON.stringify({ error: { message: "The service refused this request for now.", type: "invalid_request_error" } }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
    let completions = 0;
    const answers: FakeGatewayResponse[] = [
      fakeGatewayToolCall("read_png", "read_file", { path: "pixel.png" }),
      refusal(),
      refusal(),
      fakeGatewayFinalText("RETRY_TURN_DONE"),
      fakeGatewayFinalText("CONTINUE_TURN_DONE"),
    ];
    const refusingGateway = startDynamicFakeGateway(async (body) => {
      completions += 1;
      const next = answers.shift();
      if (!next) return new Response("unexpected request", { status: 500 });
      return typeof next === "function" ? await next(body) : next;
    }, { models: [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] }] });
    gateway = refusingGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-refused-retry-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: refusingGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: refusingGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: refusingGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${refusingGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    // A prompt that names the file would attach it too; the tool reads it.
    await session.sendText("Look at the image in this folder.");
    await session.waitForText("The provider rejected this request", TIMEOUT);
    expect(completions).toBe(3);
    const requests = refusingGateway.requests.map((request) => request.body);
    expect(requests.map(pngsIn)).toEqual([0, 1, 0]);

    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("RETRY_TURN_DONE", TIMEOUT);
    // The resend without the image was refused too, so the image was not the
    // cause: the retry sends it again, with no note in its place.
    const retry = refusingGateway.requests[3]!.body;
    expect(pngsIn(retry)).toBe(1);
    expect(retry).not.toContain("not sent: the provider refused a request that carried it.");

    await session.sendText("continue");
    await session.waitForReplyAndTurnEnd("CONTINUE_TURN_DONE", TIMEOUT);
    const later = refusingGateway.requests[4]!.body;
    expect(pngsIn(later)).toBe(1);
    expect(later).not.toContain("not sent: the provider refused a request that carried it.");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a model the person picks for a waiting subagent retries its own size refusal with fewer images", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-size-switch-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    // Large enough that leaving out one image meets a lowered size limit.
    writeFileSync(join(workspace, "a.png"), paddedPng(solidPng(4, 4), 200_000));
    writeFileSync(join(workspace, "b.png"), paddedPng(solidPng(4, 4), 200_000));

    const picked = "openai/gpt-5-mini";
    const pngsIn = (body: string) =>
      (JSON.parse(body).prompt as Array<{ content?: unknown }>)
        .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
        .filter((part) => part.type === "file" && part.mediaType === "image/png").length;
    const refuse = (status: number, message: string) => new Response(
      JSON.stringify({ error: { message, type: "invalid_request_error" } }),
      { status, headers: { "content-type": "application/json" } },
    );
    // The first model refuses every child request that carries an image as
    // too large, and the one without images for another reason, so the child
    // waits for the person. The picked model takes one image, not two.
    let sizeGateway: ReturnType<typeof startDynamicFakeGateway>;
    const childCalls: Array<{ model: string | null; pngs: number }> = [];
    sizeGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes('"main_call_1"')) return fakeGatewayFinalText("SIZE_MAIN_DONE");
      if (!body.includes("SIZE_CHILD_TASK")) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "sizer", message: "SIZE_CHILD_TASK: look at a.png and b.png" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (!body.includes('"read_a"')) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "read_a", toolName: "read_file", input: { path: "a.png" } },
          { type: "tool-call", toolCallId: "read_b", toolName: "read_file", input: { path: "b.png" } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      const model = sizeGateway.requests.at(-1)!.headers.get("ai-language-model-id");
      const pngs = pngsIn(body);
      childCalls.push({ model, pngs });
      if (model !== picked) return pngs > 0 ? refuse(413, "Request entity too large.") : refuse(400, "The service refused this request for now.");
      if (pngs > 1) return refuse(413, "Request entity too large.");
      return fakeGatewayFinalText("SIZE_CHILD_DONE");
    }, {
      models: [
        { id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] },
        { id: picked, type: "language", tags: ["tool-use", "vision", "file-input"] },
      ],
    });
    gateway = sizeGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-size-switch-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_GATEWAY_BASE_URL: sizeGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: sizeGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: sizeGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${sizeGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Ask a subagent to look at the images.");
    const card = await session.waitForPane(
      (pane) =>
        childCalls.length === 3 &&
        pane.includes("The provider rejected this request. What should fx do?") &&
        pane.includes("Stop sizer") &&
        pane.includes("Change model"),
      TIMEOUT,
    );
    // Each size refusal left out one more image, down to none.
    expect(childCalls).toEqual([{ model: MODEL, pngs: 2 }, { model: MODEL, pngs: 1 }, { model: MODEL, pngs: 0 }]);
    const option = card.split("\n").map((line) => line.match(/^\s*(\d)\)\s+(.*)$/))
      .find((match) => match?.[2].includes("Change model"));
    if (!option) throw new Error(`no Change model option in:\n${card}`);
    await session.sendKeys(option[1]);
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"), TIMEOUT);
    await session.sendLiteral(picked);
    await session.sendKeys("Enter");
    // The child either answers on the picked model, or waits on the card again.
    await session.waitForPane(
      (pane) =>
        childCalls.length >= 5 ||
        (childCalls.length === 4 &&
          pane.includes("The provider rejected this request. What should fx do?") &&
          pane.includes("Stop sizer")),
      TIMEOUT,
    );
    // The picked model starts with both images, and its own size refusal
    // leaves out one: the first model's refusals bind only that model.
    expect(childCalls.slice(3)).toEqual([{ model: picked, pngs: 2 }, { model: picked, pngs: 1 }]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  test("a model the person picks for a waiting subagent gets its own resend without a refused image", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-refused-switch-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    writeFileSync(join(workspace, "pixel.png"), solidPng(4, 4));

    const picked = "openai/gpt-5-mini";
    const pngsIn = (body: string) =>
      (JSON.parse(body).prompt as Array<{ content?: unknown }>)
        .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
        .filter((part) => part.type === "file" && part.mediaType === "image/png").length;
    const refusal = () => new Response(
      JSON.stringify({ error: { message: "The service refused this request for now.", type: "invalid_request_error" } }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
    // Each model refuses the child's requests that carry the image. The first
    // model also refuses the one without it, so the child waits for the
    // person; the model they pick answers once the image is left out.
    let switchGateway: ReturnType<typeof startDynamicFakeGateway>;
    const childCalls: Array<{ model: string | null; pngs: number }> = [];
    switchGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes('"main_call_1"')) return fakeGatewayFinalText("SWITCH_MAIN_DONE");
      if (!body.includes("SWITCH_CHILD_TASK")) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "refuser", message: "SWITCH_CHILD_TASK: look at pixel.png" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (!body.includes('"read_png"')) return fakeGatewayToolCall("read_png", "read_file", { path: "pixel.png" });
      const model = switchGateway.requests.at(-1)!.headers.get("ai-language-model-id");
      childCalls.push({ model, pngs: pngsIn(body) });
      if (pngsIn(body) > 0 || model !== picked) return refusal();
      return fakeGatewayFinalText("SWITCH_CHILD_DONE");
    }, {
      models: [
        { id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] },
        { id: picked, type: "language", tags: ["tool-use", "vision", "file-input"] },
      ],
    });
    gateway = switchGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-refused-switch-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_GATEWAY_BASE_URL: switchGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: switchGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: switchGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${switchGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Ask a subagent to look at the image.");
    const card = await session.waitForPane(
      (pane) =>
        pane.includes("The provider rejected this request. What should fx do?") &&
        pane.includes("Stop refuser") &&
        pane.includes("Change model"),
      TIMEOUT,
    );
    expect(childCalls).toEqual([{ model: MODEL, pngs: 1 }, { model: MODEL, pngs: 0 }]);
    const option = card.split("\n").map((line) => line.match(/^\s*(\d)\)\s+(.*)$/))
      .find((match) => match?.[2].includes("Change model"));
    if (!option) throw new Error(`no Change model option in:\n${card}`);
    await session.sendKeys(option[1]);
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"), TIMEOUT);
    await session.sendLiteral(picked);
    await session.sendKeys("Enter");
    // The child either answers on the picked model, or waits on the card again.
    await session.waitForPane(
      (pane) =>
        childCalls.length >= 4 ||
        (childCalls.length === 3 &&
          pane.includes("The provider rejected this request. What should fx do?") &&
          pane.includes("Stop refuser")),
      TIMEOUT,
    );
    // The picked model refused the image too, and got its own resend without it.
    expect(childCalls).toEqual([
      { model: MODEL, pngs: 1 },
      { model: MODEL, pngs: 0 },
      { model: picked, pngs: 1 },
      { model: picked, pngs: 0 },
    ]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a subagent the provider refuses tells its parent the provider's words, not agent_turn_failed", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-child-refusal-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);

    // The child's only request is refused inside a stream with status 200.
    let report: string | undefined;
    let childRequests = 0;
    const refusalGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("Subagent failed")) {
        report = body;
        return fakeGatewayFinalText("REFUSAL_MAIN_DONE");
      }
      if (body.includes('"main_call_1"')) return fakeGatewayFinalText("REFUSAL_SENT");
      if (body.includes("REFUSAL_CHILD_TASK")) {
        childRequests++;
        return fakeGatewaySse([
          { type: "error", error: { code: "cyber_policy", message: CYBER_POLICY_REFUSAL, statusCode: 400 } },
          { type: "finish", finishReason: { unified: "error" } },
        ]);
      }
      return fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "main_call_1",
          toolName: "subagent",
          input: { request: { action: "message", agent: "reviewer", message: "REFUSAL_CHILD_TASK: review the code" } },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateway = refusalGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-child-refusal-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_GATEWAY_BASE_URL: refusalGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: refusalGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: refusalGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${refusalGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Ask a subagent to review the code.");
    await session.waitForReplyAndTurnEnd("REFUSAL_MAIN_DONE", TIMEOUT);
    expect(childRequests).toBe(1);
    // The parent's model reads the provider's words in the subagent's result.
    expect(report).toContain("cyber_policy: This content was flagged for possible cybersecurity risk.");
    expect(report).not.toContain("agent_turn_failed");
    // The person sees them on the subagent's failed line too.
    const scrollback = (await session.captureFullScrollback()).replace(/\s+/g, " ");
    expect(scrollback).toContain("reviewer failed");
    expect(scrollback).toContain("cyber_policy: This content was flagged");
    expect(scrollback).not.toContain("agent_turn_failed");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a model the person picks for a subagent past the content filter's resends answers on that model", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-filter-switch-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);

    const picked = "openai/gpt-5-mini";
    // The first model's every reply to the child is blocked, so after three
    // resends the child waits for the person; the model they pick answers.
    let filterGateway: ReturnType<typeof startDynamicFakeGateway>;
    const childModels: Array<string | null> = [];
    filterGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes('"main_call_1"')) return fakeGatewayFinalText("FILTER_MAIN_DONE");
      if (!body.includes("FILTER_CHILD_TASK")) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "filtered", message: "FILTER_CHILD_TASK: say hello" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      const model = filterGateway.requests.at(-1)!.headers.get("ai-language-model-id");
      childModels.push(model);
      if (model !== picked) return fakeGatewaySse([{ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } }]);
      return fakeGatewayFinalText("FILTER_CHILD_DONE");
    }, {
      models: [
        { id: MODEL, type: "language", tags: ["tool-use"] },
        { id: picked, type: "language", tags: ["tool-use"] },
      ],
    });
    gateway = filterGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-filter-switch-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_GATEWAY_BASE_URL: filterGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: filterGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: filterGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${filterGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Ask a subagent to say hello.");
    const card = await session.waitForPane(
      (pane) =>
        childModels.length === 4 &&
        pane.includes("Blocked by the content filter. What should fx do?") &&
        pane.includes("Open filtered's screen"),
      TIMEOUT,
    );
    // The card offers no model change for a block, so the person opens the
    // subagent's screen and types the model there.
    const option = card.split("\n").map((line) => line.match(/^\s*(\d)\)\s+(.*)$/))
      .find((match) => match?.[2].includes("Open filtered's screen"));
    if (!option) throw new Error(`no Open screen option in:\n${card}`);
    await session.sendKeys(option[1]);
    await session.waitForPane((pane) => pane.includes("Blocked by the content filter") && !pane.includes("Open filtered's screen"), TIMEOUT);
    await session.sendText(`/model ${picked}`);
    await session.waitForPane(() => childModels.length >= 5, TIMEOUT);
    // The request the filter blocked went out again on the picked model.
    expect(childModels).toEqual([MODEL, MODEL, MODEL, MODEL, picked]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a waiting subagent switched back to a model that had its resend without a refused image gets no second one", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-refused-switch-back-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    writeFileSync(join(workspace, "pixel.png"), solidPng(4, 4));

    const picked = "openai/gpt-5-mini";
    const pngsIn = (body: string) =>
      (JSON.parse(body).prompt as Array<{ content?: unknown }>)
        .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
        .filter((part) => part.type === "file" && part.mediaType === "image/png").length;
    const refusal = () => new Response(
      JSON.stringify({ error: { message: "The service refused this request for now.", type: "invalid_request_error" } }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
    // Each model refuses every request of the child's, so the child waits
    // for the person after each model's resend without the image.
    let switchGateway: ReturnType<typeof startDynamicFakeGateway>;
    const childCalls: Array<{ model: string | null; pngs: number }> = [];
    switchGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes('"main_call_1"')) return fakeGatewayFinalText("SWITCH_MAIN_DONE");
      if (!body.includes("SWITCH_CHILD_TASK")) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "refuser", message: "SWITCH_CHILD_TASK: look at pixel.png" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (!body.includes('"read_png"')) return fakeGatewayToolCall("read_png", "read_file", { path: "pixel.png" });
      const model = switchGateway.requests.at(-1)!.headers.get("ai-language-model-id");
      childCalls.push({ model, pngs: pngsIn(body) });
      return refusal();
    }, {
      models: [
        { id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] },
        { id: picked, type: "language", tags: ["tool-use", "vision", "file-input"] },
      ],
    });
    gateway = switchGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-refused-switch-back-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_GATEWAY_BASE_URL: switchGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: switchGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: switchGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${switchGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Ask a subagent to look at the image.");
    const onCard = (calls: number) => (pane: string) =>
      childCalls.length === calls &&
      pane.includes("The provider rejected this request. What should fx do?") &&
      pane.includes("Stop refuser") &&
      pane.includes("Change model");
    const pick = async (card: string, model: string) => {
      const option = card.split("\n").map((line) => line.match(/^\s*(\d)\)\s+(.*)$/))
        .find((match) => match?.[2].includes("Change model"));
      if (!option) throw new Error(`no Change model option in:\n${card}`);
      await session!.sendKeys(option[1]);
      await session!.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"), TIMEOUT);
      await session!.sendLiteral(model);
      await session!.sendKeys("Enter");
    };
    await pick(await session.waitForPane(onCard(2), TIMEOUT), picked);
    await pick(await session.waitForPane(onCard(4), TIMEOUT), MODEL);
    // Back on the first model, which already had its resend without the
    // image in this step, the refusal goes to the card, or a resend comes.
    await session.waitForPane((pane) => childCalls.length >= 6 || onCard(5)(pane), TIMEOUT);
    expect(childCalls).toEqual([
      { model: MODEL, pngs: 1 },
      { model: MODEL, pngs: 0 },
      { model: picked, pngs: 1 },
      { model: picked, pngs: 0 },
      { model: MODEL, pngs: 1 },
    ]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  test("a gif the provider refuses breaks no later turn of the session", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-refused-gif-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);
    writeFileSync(join(workspace, "bug528.gif"), solidGif(64, 48, [0, 1, 2, 3]));

    // A provider that takes no GIF refuses every request that carries one,
    // as the one that refused an animated GIF did, turn after turn.
    const gifsIn = (body: string) =>
      (JSON.parse(body).prompt as Array<{ content?: unknown }>)
        .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
        .filter((part) => part.type === "file" && part.mediaType === "image/gif").length;
    let refusals = 0;
    const answers: FakeGatewayResponse[] = [
      fakeGatewayToolCall("read_gif", "read_file", { path: "bug528.gif" }),
      fakeGatewayFinalText("GIF_TURN_DONE"),
      fakeGatewayFinalText("CONTINUE_TURN_DONE"),
    ];
    const refusingGateway = startDynamicFakeGateway(async (body) => {
      if (gifsIn(body) > 0) {
        refusals += 1;
        return new Response(
          JSON.stringify({ error: { message: "Unsupported image type: image/gif", type: "invalid_request_error" } }),
          { status: 400, headers: { "content-type": "application/json" } },
        );
      }
      const next = answers.shift();
      if (!next) return new Response("unexpected request", { status: 500 });
      return typeof next === "function" ? await next(body) : next;
    }, { models: [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] }] });
    gateway = refusingGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-refused-gif-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: refusingGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: refusingGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: refusingGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${refusingGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    // A prompt that names the file would attach it too; the tool reads it.
    await session.sendText("Look at the gif in this folder.");
    await session.waitForReplyAndTurnEnd("GIF_TURN_DONE", TIMEOUT);
    expect(refusals).toBe(1);
    await session.waitForText("The provider refused a request with 1 new image, so fx sent it again without the image.", TIMEOUT);

    await session.sendText("continue");
    await session.waitForReplyAndTurnEnd("CONTINUE_TURN_DONE", TIMEOUT);
    // The later turn leaves the refused image out, so nothing is refused again.
    expect(refusals).toBe(1);
    const last = refusingGateway.requests.at(-1)!.body;
    expect(gifsIn(last)).toBe(0);
    expect(last).toContain("not sent: the provider refused a request that carried it.");

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("The provider rejected this request");
    expect(scrollback).not.toContain("Cancelled");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  }, TIMEOUT * 2);

  test("a failed model catalog retries in the background without stalling prompts", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-catalog-retry-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);

    // The startup catalog load fails fast. Every later catalog request hangs,
    // like an endpoint that stopped answering.
    const releaseHungCatalogs: Array<() => void> = [];
    const catalogGateway = startFakeGateway(
      [fakeGatewayFinalText("FIRST_PROMPT_OK"), fakeGatewayFinalText("SECOND_PROMPT_OK")],
      {
        models: () => {
          if (catalogGateway.modelRequests.length === 1) {
            return new Response("catalog unavailable", { status: 503 });
          }
          return new Promise<Response>((resolve) => {
            releaseHungCatalogs.push(() => resolve(new Response("catalog unavailable", { status: 503 })));
          });
        },
      },
    );
    gateway = catalogGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-catalog-retry-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: catalogGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: catalogGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: catalogGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${catalogGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await waitForCondition(() => catalogGateway.modelRequests.length === 1, "startup catalog request");

      // Past the first backoff window, a prompt starts one catalog retry that
      // never answers. The prompt must not wait for it.
      await Bun.sleep(5_500);
      await session.sendText("First prompt.");
      await session.waitForReplyAndTurnEnd("FIRST_PROMPT_OK", 10_000);
      await waitForCondition(() => catalogGateway.modelRequests.length === 2, "background catalog retry");

      // A second prompt joins the retry already in flight instead of starting one.
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("Second prompt.");
      await session.waitForReplyAndTurnEnd("SECOND_PROMPT_OK", 10_000);
      expect(catalogGateway.modelRequests).toHaveLength(2);

      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      for (const release of releaseHungCatalogs) release();
    }
  }, TIMEOUT * 2);

  test("a slow first model catalog load does not hold the first prompt's request", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-catalog-slow-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);

    // On a slow link the startup catalog load can take far longer than the
    // turn should wait. This one answers only when the test lets it.
    let releaseCatalog: (() => void) | null = null;
    const catalogGateway = startFakeGateway([fakeGatewayFinalText("SLOW_CATALOG_PROMPT_OK")], {
      models: () => new Promise<Response>((resolve) => {
        releaseCatalog = () => resolve(Response.json({ data: [{ id: MODEL, type: "language", tags: ["tool-use"] }] }));
      }),
    });
    gateway = catalogGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-catalog-slow-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: catalogGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: catalogGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: catalogGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${catalogGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await waitForCondition(() => catalogGateway.modelRequests.length === 1, "startup catalog request");

      // The request goes out within the bound fx waits for the catalog, with
      // the catalog still loading.
      const sentAt = Date.now();
      await session.sendText("Prompt while the catalog loads.");
      await waitForCondition(() => catalogGateway.requests.length === 1, "first prompt request");
      expect(Date.now() - sentAt).toBeLessThan(10_000);
      expect(releaseCatalog).not.toBeNull();
      await session.waitForReplyAndTurnEnd("SLOW_CATALOG_PROMPT_OK", 10_000);
      expect(catalogGateway.modelRequests).toHaveLength(1);

      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      releaseCatalog?.();
    }
  }, TIMEOUT * 2);

  test("a slow first model catalog load leaves a set effort without a false notice", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-catalog-slow-effort-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ effort: "high" }));
    const workspace = realpathSync(workspacePath);

    // On a slow link the startup catalog load can take far longer than the
    // turn should wait. This one answers only when the test lets it.
    let releaseCatalog: (() => void) | null = null;
    const catalogGateway = startFakeGateway([fakeGatewayFinalText("SLOW_CATALOG_PROMPT_OK")], {
      models: () => new Promise<Response>((resolve) => {
        releaseCatalog = () => resolve(Response.json({ data: [{
          id: MODEL,
          type: "language",
          tags: ["reasoning", "tool-use"],
          reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
        }] }));
      }),
    });
    gateway = catalogGateway;

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 120,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-catalog-slow-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: catalogGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: catalogGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: catalogGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${catalogGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await waitForCondition(() => catalogGateway.modelRequests.length === 1, "startup catalog request");

      // The request goes out within the bound fx waits for the catalog, with
      // the catalog still loading.
      const sentAt = Date.now();
      await session.sendText("Prompt while the catalog loads.");
      await waitForCondition(() => catalogGateway.requests.length === 1, "first prompt request");
      expect(Date.now() - sentAt).toBeLessThan(10_000);
      expect(releaseCatalog).not.toBeNull();
      const scrollback = await session.waitForReplyAndTurnEnd("SLOW_CATALOG_PROMPT_OK", 10_000);
      expect(catalogGateway.modelRequests).toHaveLength(1);
      // The catalog has not said which efforts the model takes, so fx makes
      // no claim that "high" is not available.
      expect(scrollback).not.toContain("is not available");
      expect(await session.captureFullScrollback()).not.toContain("is not available");

      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      releaseCatalog?.();
    }
  }, TIMEOUT * 2);

  test("the transcript names the connection failure once when the model catalog cannot connect", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-catalog-refused-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ fast_mode: true }));
    const workspace = realpathSync(workspacePath);

    // A free port, closed again, so every catalog request is refused.
    const probe = createServer();
    await new Promise<void>(resolve => probe.listen(0, "127.0.0.1", resolve));
    const refusedPort = (probe.address() as AddressInfo).port;
    await new Promise<void>(resolve => probe.close(() => resolve()));
    gateway = startFakeGateway([fakeGatewayFinalText("REFUSED_CATALOG_PROMPT_OK")]);

    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      width: 160,
      height: 40,
      env: {
        HOME: home,
        TMPDIR: root,
        AI_GATEWAY_API_KEY: "fake-catalog-refused-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `http://127.0.0.1:${refusedPort}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run without the catalog.");
    await session.waitForReplyAndTurnEnd("REFUSED_CATALOG_PROMPT_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback.split(CATALOG_CONNECT_FAST_NOTICE)).toHaveLength(2);
    expect(scrollback).not.toContain("Fast mode is unavailable");
    expect(scrollback).not.toContain("aren't reaching the model right now");

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  test("file edits keep earlier instruction bytes stable", async () => {
    const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
      "fx-tui-stable-verification-",
      [
        fakeGatewayToolCall("write_first", "write_file", { path: "first.txt", content: "first\n" }),
        fakeGatewayToolCall("write_second", "write_file", { path: "second.txt", content: "second\n" }),
        fakeGatewayFinalText("STABLE_VERIFICATION_DONE"),
      ],
    );
    await session!.sendText("Create first.txt and second.txt with their respective contents.");
    await session!.waitForText("STABLE_VERIFICATION_DONE", TIMEOUT);
    await session!.waitForComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(3);
    const instructions = queuedGateway.requests.map((request) =>
      JSON.parse(request.body).prompt.filter((message: { role: string }) => message.role === "system")
    );
    expect(instructions[0].length).toBeGreaterThan(0);
    expect(instructions[1]).toEqual(instructions[0]);
    expect(instructions[2]).toEqual(instructions[0]);
    const instructionText = JSON.stringify(instructions[0]);
    expect(instructionText).not.toContain("Tests under tests/evals");
    expect(instructionText).not.toContain("verify with focused checks");
    expect(readFileSync(join(root!, "workspace", "first.txt"), "utf8")).toBe("first\n");
    expect(readFileSync(join(root!, "workspace", "second.txt"), "utf8")).toBe("second\n");
    expect(await session!.captureFullScrollback()).toContain("STABLE_VERIFICATION_DONE");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test("interactive launch flags override model effort and fast mode", async () => {
    const LAUNCH_MODEL = "provider/launch-model";
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-launch-flags-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const workspace = realpathSync(workspacePath);

    const queuedGateway = startFakeGateway([
      fakeGatewayFinalText("LAUNCH_FLAGS_OK"),
      fakeGatewayFinalText("RESUME_FLAGS_OK"),
    ], {
      models: [{
        id: LAUNCH_MODEL,
        type: "language",
        tags: ["tool-use", "reasoning"],
        fast_options: [{ type: "toggle" }],
        reasoning_options: [{ type: "effort", values: ["low", "high"] }],
      }],
    });
    gateway = queuedGateway;

    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --model ${LAUNCH_MODEL} --effort high --fast`,
      cwd: workspace,
      width: 72,
      height: 24,
      minimumHistoryLines: 200,
      stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-launch-flags-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: undefined,
      },
    });
    await session.waitForText("launch-model · high · ⚡︎", TIMEOUT);

    await session.sendText("Prove the launch flags.");
    await session.waitForText("LAUNCH_FLAGS_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);

    expect(queuedGateway.requests).toHaveLength(1);
    expect(queuedGateway.requests[0]!.headers.get("ai-language-model-id")).toBe(LAUNCH_MODEL);
    const request = JSON.parse(queuedGateway.requests[0]!.body);
    expect(request).toMatchObject({
      reasoning: "high",
      providerOptions: { gateway: { speed: "fast" } },
    });

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    await session.kill();
    // The first launch's flags are the session's choices; the resume leg's
    // flags replace them.
    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --fast --effort low --model ${LAUNCH_MODEL} --resume last`,
      cwd: workspace,
      width: 72,
      height: 24,
      minimumHistoryLines: 200,
      stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-launch-flags-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: undefined,
      },
    });
    await session.waitForText("launch-model · low · ⚡︎", TIMEOUT);

    await session.sendText("Continue with the resume flags.");
    await session.waitForText("RESUME_FLAGS_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);

    expect(queuedGateway.requests).toHaveLength(2);
    const resumedRequest = JSON.parse(queuedGateway.requests[1]!.body);
    expect(queuedGateway.requests[1]!.headers.get("ai-language-model-id")).toBe(LAUNCH_MODEL);
    expect(resumedRequest).toMatchObject({
      reasoning: "low",
      providerOptions: { gateway: { speed: "fast" } },
    });

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  test("resumed fast session shows the fast mark when the settings moved to another model", async () => {
    const SESSION_MODEL = "provider/session-model";
    const SETTINGS_MODEL = "provider/settings-model";
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-resume-fast-mark-")));
    const home = join(root, "home");
    const workspacePath = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    const settingsPath = join(home, ".fx", "settings.json");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspacePath, { recursive: true });
    const workspace = realpathSync(workspacePath);
    const writeSettings = (model: string) =>
      writeFileSync(settingsPath, JSON.stringify({ model, fast_mode: true, fast_mode_model_bound: true }) + "\n");

    const queuedGateway = startFakeGateway([
      fakeGatewayFinalText("FIRST_LEG_OK"),
      fakeGatewayFinalText("RESUMED_LEG_OK"),
    ], {
      models: [SESSION_MODEL, SETTINGS_MODEL].map((id) => ({
        id,
        type: "language",
        tags: ["tool-use"],
        fast_options: [{ type: "toggle" }],
      })),
    });
    gateway = queuedGateway;
    const launch = (cmd: string) =>
      TmuxSession.create({
        cmd,
        cwd: workspace,
        width: 72,
        height: 24,
        minimumHistoryLines: 200,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-resume-fast-mark-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: undefined,
        },
      });

    writeSettings(SESSION_MODEL);
    session = await launch(shellQuote(FX_BIN));
    await session.waitForText("session-model · ⚡︎", TIMEOUT);
    await session.sendText("Start the session.");
    await session.waitForText("FIRST_LEG_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    await session.kill();

    // The session keeps its own model and fast mode; the settings now name another model, so the
    // resumed selection no longer matches the one fast mode was bound to.
    writeSettings(SETTINGS_MODEL);
    session = await launch(`${shellQuote(FX_BIN)} --resume last`);
    await session.waitForText("session-model · ⚡︎", TIMEOUT);

    await session.sendText("Continue the session.");
    await session.waitForText("RESUMED_LEG_OK", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(2);
    expect(queuedGateway.requests[1]!.headers.get("ai-language-model-id")).toBe(SESSION_MODEL);
    expect(JSON.parse(queuedGateway.requests[1]!.body)).toMatchObject({
      providerOptions: { gateway: { speed: "fast" } },
    });

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);

  test(
    "clear response language mismatch never reaches TUI scrollback",
    async () => {
      const rejected = "我会先检查锁文件和依赖清单。";
      const accepted = "I will inspect the lockfile next.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-response-language-retry-",
        [
          fakeGatewayFinalText(rejected),
          fakeGatewayFinalText(accepted),
        ],
      );

      await session!.sendText(
        "The lockfile is broken again. Say what you will inspect next.",
      );
      await session!.waitForText(accepted, TIMEOUT);
      await session!.waitForComposer(TIMEOUT);

      const scrollback = await session!.captureFullScrollback();
      expect(scrollback).toContain(accepted);
      expect(scrollback).not.toContain(rejected);
      expect(queuedGateway.requests).toHaveLength(2);
      expect(queuedGateway.requests[1]!.body).toContain(
        "The previous candidate used a different language",
      );
      expect(session!.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session!.kill();
      session = null;
    },
    TIMEOUT * 2,
  );

  test(
    "held language gate past 4 KiB withholds undecided code block while Generating and commits full reply once",
    async () => {
      const held = heldFakeGatewayFinalText();
      try {
        const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
          "fx-tui-staged-4k-accept-",
          [() => held.response],
        );

        await session!.sendText(
          "The lockfile is broken again. Say what you will inspect next.",
        );
        await waitForCondition(
          () => queuedGateway.requests.length === 1,
          "staged accept request",
        );

        let sentBytes = 0;
        const send = (chunk: string) => {
          sentBytes += Buffer.byteLength(chunk);
          held.send(chunk);
        };
        send("```txt\n");
        for (let i = 1; i <= 85; i++) {
          const id = String(i).padStart(3, "0");
          send(`row-${id} 1234567890 1234567890 1234567890 123456789\n`);
        }
        send("```\n");
        expect(sentBytes).toBeGreaterThan(4096);
        send("HELD_AFTER_4K_READY ");

        // While held past 4 KiB, wait deterministically until fx has processed
        // >4 KiB of chunks (↓1.xk token progress) and verify zero unaccepted
        // lines were painted on screen (UI-3.6).
        const heldPane = await session!.waitForPane(
          (pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane),
          TIMEOUT,
        );
        expect(heldPane).not.toContain("row-001");
        expect(heldPane).not.toContain("HELD_AFTER_4K_READY");

        held.release("DONE_AFTER_4K.");
        await session!.waitForReplyAndTurnEnd("DONE_AFTER_4K.", TIMEOUT);
        await session!.waitForComposer(TIMEOUT);

        const scrollback = await session!.captureFullScrollback();
        expect(scrollback).toContain("row-001");
        expect(scrollback).toContain("row-085");
        expect(scrollback).toContain("DONE_AFTER_4K.");
        expect(scrollback.split("HELD_AFTER_4K_READY").length - 1).toBe(1);
        expect(queuedGateway.requests).toHaveLength(1);
        expect(session!.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session!.kill();
        session = null;
      } finally {
        held.dispose();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "held language gate at 155x79 withholds undecided 45x105 lines past 4 KiB while streaming and retains partial rows once on cancel",
    async () => {
      const held = heldFakeGatewayFinalText();
      const nextReply = "NEXT_TURN_CLEAN_45X105.";
      try {
        const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
          "fx-tui-staged-45x105-",
          [() => held.response, fakeGatewayFinalText(nextReply)],
          { width: 155, height: 79 },
        );

        await session!.sendText(
          "The lockfile is broken again. Say what you will inspect next.",
        );
        await waitForCondition(
          () => queuedGateway.requests.length === 1,
          "staged 45x105 request",
        );

        let sentBytes = 0;
        const send = (chunk: string) => {
          sentBytes += Buffer.byteLength(chunk);
          held.send(chunk);
        };
        send("```txt\n");
        const filler = "1234567890 ".repeat(8) + "12345678";
        for (let i = 1; i <= 45; i++) {
          const id = String(i).padStart(3, "0");
          const line = `vis-${id} ${filler}\n`;
          expect(Buffer.byteLength(line)).toBe(105);
          send(line);
        }
        send("```\n");
        expect(sentBytes).toBeGreaterThan(4096);
        send("EXTRA_VISIBLE_45X105");

        const heldPane = await session!.waitForPane(
          (pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane),
          TIMEOUT,
        );
        expect(heldPane).not.toContain("vis-001");
        expect(heldPane).not.toContain("vis-045");
        expect(heldPane).not.toContain("EXTRA_VISIBLE_45X105");

        await session!.sendInterruptEscapePair(TIMEOUT);
        await session!.waitForText("Cancelled", TIMEOUT);
        held.dispose();
        await session!.waitForComposer(TIMEOUT);

        await session!.sendText("Say hello in one word.");
        await session!.waitForReplyAndTurnEnd(nextReply, TIMEOUT);
        await session!.waitForComposer(TIMEOUT);

        const scrollback = await session!.captureFullScrollback();
        for (let i = 1; i <= 45; i++) {
          expect(scrollback.split(`vis-${String(i).padStart(3, "0")}`).length - 1).toBe(1);
        }
        expect(scrollback.split("EXTRA_VISIBLE_45X105").length - 1).toBe(1);
        expect(scrollback.indexOf("EXTRA_VISIBLE_45X105")).toBeLessThan(scrollback.indexOf("Cancelled"));
        expect(scrollback.split(nextReply).length - 1).toBe(1);
        expect(session!.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session!.kill();
        session = null;
      } finally {
        held.dispose();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "held language gate past 4 KiB never draws rejected CJK text before retry and commits only the English retry",
    async () => {
      const held = heldFakeGatewayFinalText();
      const accepted = "RETRY_ENGLISH_ACCEPTED_4K.";
      try {
        const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
          "fx-tui-staged-4k-reject-",
          [() => held.response, fakeGatewayFinalText(accepted)],
        );
        const home = join(root!, "home");

        await session!.sendText(
          "The lockfile is broken again. Say what you will inspect next.",
        );
        await waitForCondition(
          () => queuedGateway.requests.length === 1,
          "staged reject request",
        );

        let sentBytes = 0;
        for (let i = 1; i <= 85; i++) {
          const id = String(i).padStart(3, "0");
          const line = `第${id}行：我会先检查锁文件和依赖清单配置。\n`;
          sentBytes += Buffer.byteLength(line);
          held.send(line);
        }
        expect(sentBytes).toBeGreaterThan(4096);
        held.send("末尾待检行继续检查锁文件。\n");

        // Live Generating + token progress proves fx received >4 KiB of chunks
        // while ZERO CJK text is ever painted on screen (UI-3.6).
        const heldPane = await session!.waitForPane(
          (pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane),
          TIMEOUT,
        );
        expect(heldPane).not.toContain("末尾待检行继续检查锁文件");
        expect(heldPane).not.toContain("第001行");
        expect(heldPane).not.toContain("第085行");

        held.release("");
        await session!.waitForReplyAndTurnEnd(accepted, TIMEOUT);
        await session!.waitForComposer(TIMEOUT);

        const scrollback = await session!.captureFullScrollback();
        expect(scrollback).toContain(accepted);
        expect(scrollback.split(accepted).length - 1).toBe(1);
        expect(scrollback).not.toContain("末尾待检行继续检查锁文件");
        expect(scrollback).not.toContain("第001行");
        expect(queuedGateway.requests).toHaveLength(2);
        expect(queuedGateway.requests[1]!.body).toContain(
          "The previous candidate used a different language",
        );

        const sessions = rootSessionIds(home);
        expect(sessions).toHaveLength(1);
        const stored = savedText(home, sessions[0]!);
        expect(stored).toContain(accepted);
        expect(stored).not.toContain("末尾待检行继续检查锁文件");
        expect(stored).not.toContain("第001行");
        expect(session!.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session!.kill();
        session = null;
      } finally {
        held.dispose();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "cancelling held wrong-language CJK text past 4 KiB drops it without ever drawing or saving it",
    async () => {
      const held = heldFakeGatewayFinalText();
      const nextReply = "CLEAN_NEXT_TURN_AFTER_CJK_CANCEL.";
      try {
        const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
          "fx-tui-staged-4k-cjk-cancel-",
          [() => held.response, fakeGatewayFinalText(nextReply)],
        );
        const home = join(root!, "home");

        await session!.sendText(
          "The lockfile is broken again. Say what you will inspect next.",
        );
        await waitForCondition(
          () => queuedGateway.requests.length === 1,
          "staged CJK cancel request",
        );

        let sentBytes = 0;
        for (let i = 1; i <= 85; i++) {
          const id = String(i).padStart(3, "0");
          const line = `第${id}行：我会先检查锁文件和依赖清单配置。\n`;
          sentBytes += Buffer.byteLength(line);
          held.send(line);
        }
        expect(sentBytes).toBeGreaterThan(4096);

        const heldPane = await session!.waitForPane(
          (pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane),
          TIMEOUT,
        );
        expect(heldPane).not.toContain("第001行");
        expect(heldPane).not.toContain("第085行");

        await session!.sendInterruptEscapePair(TIMEOUT);
        await session!.waitForText("Cancelled", TIMEOUT);
        held.dispose();
        await session!.waitForComposer(TIMEOUT);

        await session!.sendText("Say hello in one word.");
        await session!.waitForReplyAndTurnEnd(nextReply, TIMEOUT);
        await session!.waitForComposer(TIMEOUT);

        const scrollback = await session!.captureFullScrollback();
        expect(scrollback).not.toContain("第001行");
        expect(scrollback).not.toContain("第085行");
        expect(scrollback.split(nextReply).length - 1).toBe(1);

        const sessions = rootSessionIds(home);
        expect(sessions).toHaveLength(1);
        const stored = savedText(home, sessions[0]!);
        expect(stored).not.toContain("第001行");
        expect(stored).not.toContain("第085行");
        expect(stored).toContain(nextReply);
        expect(session!.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session!.kill();
        session = null;
      } finally {
        held.dispose();
      }
    },
    TIMEOUT * 2,
  );

  for (const mode of ["SIGTERM", "SIGHUP", "/exit"] as const) {
    test(
      `held English code block past 4 KiB prints once before exit hint on ${mode}, while held CJK is dropped`,
      async () => {
        // 1. Eligible/undecidable held English code block (64 rows, includes control chars).
        {
          const held = heldFakeGatewayFinalText();
          try {
            const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
              `fx-tui-exit-en-${mode.replace("/", "")}-`,
              [() => held.response],
              { width: 140, height: 40, remainOnExit: true },
            );
            const home = join(root!, "home");

            await session!.sendText(
              "The lockfile is broken again. Say what you will inspect next.",
            );
            await waitForCondition(
              () => queuedGateway.requests.length === 1,
              `exit ${mode} English request`,
            );

            let sentBytes = 0;
            const send = (chunk: string) => {
              sentBytes += Buffer.byteLength(chunk);
              held.send(chunk);
            };
            send("```txt\n");
            for (let i = 1; i <= 64; i++) {
              const id = String(i).padStart(3, "0");
              if (i === 32) {
                send(`exrow-${id} CTRL \x1b]52;c;SGVsbG8=\x07 \x1b[31;31H ENDCTRL 1234567890 1234567890\n`);
              } else {
                send(`exrow-${id} 1234567890 1234567890 1234567890 1234567890 1234567890\n`);
              }
            }
            expect(sentBytes).toBeGreaterThan(4096);

            const heldPane = await session!.waitForPane(
              (pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane),
              TIMEOUT,
            );
            expect(heldPane).not.toContain("exrow-001");
            expect(heldPane).not.toContain("exrow-064");

            if (mode === "/exit") {
              await session!.sendText("/exit");
            } else {
              const pid = session!.processPid();
              expect(pid).toBeGreaterThan(0);
              process.kill(pid, mode);
            }
            await waitForCondition(
              () => !session!.isPaneAlive(),
              `exit ${mode} English pane dead`,
              TIMEOUT,
            );
            held.dispose();

            const scrollback = await session!.captureFullScrollback();
            const hintIdx = scrollback.indexOf("fx --resume");
            for (let i = 1; i <= 64; i++) {
              const marker = `exrow-${String(i).padStart(3, "0")}`;
              expect(scrollback.split(marker).length - 1).toBe(1);
              if (hintIdx >= 0) expect(scrollback.indexOf(marker)).toBeLessThan(hintIdx);
            }
            expect(hintIdx).toBeGreaterThanOrEqual(0);
            expect(scrollback).toContain("\\x1b]52;c;SGVsbG8=\\x07");
            if (mode === "/exit") {
              const sessions = rootSessionIds(home);
              expect(sessions).toHaveLength(1);
              const stored = savedText(home, sessions[0]!);
              expect(stored).toContain("exrow-001");
              expect(stored).toContain("exrow-064");
            }
            expect(readFileSync(stderrPath, "utf8")).toBe("");
            await session!.kill();
            session = null;
          } finally {
            held.dispose();
          }
        }

        // 2. Wrong-language held CJK text (>4 KiB) is dropped on exit (never printed or saved).
        {
          const held = heldFakeGatewayFinalText();
          try {
            const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
              `fx-tui-exit-cjk-${mode.replace("/", "")}-`,
              [() => held.response],
              { width: 120, height: 36, remainOnExit: true },
            );
            const home = join(root!, "home");

            await session!.sendText(
              "The lockfile is broken again. Say what you will inspect next.",
            );
            await waitForCondition(
              () => queuedGateway.requests.length === 1,
              `exit ${mode} CJK request`,
            );

            let sentBytes = 0;
            for (let i = 1; i <= 64; i++) {
              const id = String(i).padStart(3, "0");
              const line = `第${id}行：我会先检查锁文件和依赖清单配置，并输出诊断信息。\n`;
              sentBytes += Buffer.byteLength(line);
              held.send(line);
            }
            expect(sentBytes).toBeGreaterThan(4096);

            const heldPane = await session!.waitForPane(
              (pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane),
              TIMEOUT,
            );
            expect(heldPane).not.toContain("第001行");
            expect(heldPane).not.toContain("第064行");

            if (mode === "/exit") {
              await session!.sendText("/exit");
            } else {
              const pid = session!.processPid();
              expect(pid).toBeGreaterThan(0);
              process.kill(pid, mode);
            }
            await waitForCondition(
              () => !session!.isPaneAlive(),
              `exit ${mode} CJK pane dead`,
              TIMEOUT,
            );
            held.dispose();

            const scrollback = await session!.captureFullScrollback();
            expect(scrollback).not.toContain("第001行");
            expect(scrollback).not.toContain("第064行");
            const sessions = rootSessionIds(home);
            if (sessions.length > 0) {
              const stored = savedText(home, sessions[0]!);
              expect(stored).not.toContain("第001行");
              expect(stored).not.toContain("第064行");
            }
            expect(readFileSync(stderrPath, "utf8")).toBe("");
            await session!.kill();
            session = null;
          } finally {
            held.dispose();
          }
        }
      },
      TIMEOUT * 3,
    );
  }

  test(
    "full-window output limit is bounded in the agent request",
    async () => {
      const model = "meta/muse-spark-1.2-contributor";
      const finalText = "Full-window output limit bounded.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-full-window-output-limit-",
        [fakeGatewayFinalText(finalText)],
        {
          model,
          models: [{
            id: model,
            type: "language",
            tags: ["reasoning", "tool-use", "implicit-caching", "file-input", "vision"],
            context_window: 1_048_576,
            max_tokens: 1_048_576,
          }],
          settings: { model },
        },
      );
      await waitForCondition(
        () => queuedGateway.modelRequests.length === 1,
        "full-window model catalog",
      );

      await session!.sendText("hi");
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForComposer(TIMEOUT);

      expect(queuedGateway.modelRequests).toHaveLength(1);
      expect(queuedGateway.requests).toHaveLength(1);
      expect(JSON.parse(queuedGateway.requests[0]!.body).maxOutputTokens).toBe(65_536);
      expect(session!.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session!.kill();
      session = null;
    },
    TIMEOUT * 2,
  );

  test(
    "a prompt's request waits for the retry of a model catalog that failed to load",
    async () => {
      const model = "zai/glm-5.3";
      const finalText = "Catalog retry reached the first request.";
      let catalogUp = false;
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-catalog-retry-",
        [fakeGatewayFinalText(finalText)],
        {
          model,
          models: async () => {
            if (!catalogUp) return new Response("catalog unavailable", { status: 503 });
            // Slower than building the request, which goes out first unless it
            // waits, and well inside the two seconds a request waits.
            await Bun.sleep(750);
            return [{
              id: model,
              type: "language",
              tags: ["reasoning", "tool-use"],
              context_window: 1_000_000,
              max_tokens: 1_000_000,
            }];
          },
          settings: { model },
        },
      );
      await waitForCondition(
        () => queuedGateway.modelRequests.length >= 1,
        "the failed startup catalog load",
      );
      // The first retry after a failure waits five seconds; this only paces
      // the prompt past it, and the request count below proves the retry ran.
      await Bun.sleep(5_500);
      const failedLoads = queuedGateway.modelRequests.length;
      catalogUp = true;

      await session!.sendText("hi");
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForComposer(TIMEOUT);

      expect(queuedGateway.modelRequests.length).toBe(failedLoads + 1);
      expect(queuedGateway.requests).toHaveLength(1);
      // The full-window catalog limit is bounded, as the retried catalog says.
      expect(JSON.parse(queuedGateway.requests[0]!.body).maxOutputTokens).toBe(65_536);
      expect(session!.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session!.kill();
      session = null;
    },
    TIMEOUT * 2,
  );

  test(
    "live token counter includes submitted input, reasoning, and streamed text",
    async () => {
      const hold: TokenProgressHoldState = { started: false, cancelled: false };
      const finalSentinel = "FX_LIVE_TOKEN_COUNTER_COMPLETE";
      const streamedText = `${"streaming output\n".repeat(256)}${finalSentinel}`;
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-live-token-counter-",
        [
          () =>
            stagedTokenProgressResponse(
              hold,
              "reasoning tokens should advance while hidden from the transcript",
              streamedText,
            ),
        ],
      );

      await session!.sendText("Exercise the live token counter.");
      const reasoningPane = await waitForScrollback(
        session!,
        (value) =>
          /Thinking \(\d+s\) \(↑8 ↓[1-9]\d*(?:\.\d)?k?\)/.test(
            value,
          ),
        "reasoning token progress",
      );
      expect(reasoningPane).not.toContain(
        "reasoning tokens should advance while hidden from the transcript",
      );
      expect(queuedGateway.requests).toHaveLength(1);

      hold.sendContent?.();
      const streamingPane = await waitForScrollback(
        session!,
        (value) =>
          streamingOutputTokens(value) !== null &&
          !value.includes(finalSentinel),
        "first estimated live token progress while text is paced",
      );
      const firstOutputTokens = streamingOutputTokens(streamingPane)!;

      hold.sendMoreContent?.();
      const laterStreamingPane = await waitForScrollback(
        session!,
        (value) => {
          const outputTokens = streamingOutputTokens(value);
          return outputTokens !== null &&
            outputTokens > firstOutputTokens;
        },
        "increasing estimated live token progress",
      );
      expect(streamingOutputTokens(laterStreamingPane)).toBeGreaterThan(
        firstOutputTokens,
      );

      hold.finish?.();
      await session!.waitForText(finalSentinel, TIMEOUT);
      const finalScrollback = await waitForScrollback(
        session!,
        (value) =>
          value.includes(finalSentinel) &&
          / {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m) \(↑8 ↓20k\)/.test(
            value,
          ),
        "final compact token summary",
      );
      expect(finalScrollback).toContain(finalSentinel);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "TUI shows streamed words formatted before their line ends",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-streamed-words-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const prompt = "Stream the formatted reply.";
      const calibration = "Calibration **bold** line.\n\n";
      const openRun = "Streaming **bold";
      // The last two words wait: a later word could still move them to another row.
      const closedRun = " words** and then more";
      const streamedRest = " `code` here.\n\n| a | b |";
      const ending = "\n|---|---|\n| 1 | 2 |\n\nDone.\n";
      const fullReply = `${calibration}${openRun}${closedRun}${streamedRest}${ending}`;
      const boldSgr = /\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/;
      const sgrBeforeBold = (row: string) =>
        row.slice(0, row.indexOf("bold")).match(/(?:\x1b\[[0-9;]*m)+$/)?.[0] ?? "";
      const summaryRow = /^\s*\d+(?:h\d+m\d+s|m\d+s|s) \(↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?\)\s*$/m;
      const rowsOf = (text: string) =>
        text
          .replace(/\b\d+(?:h\d+m\d+s|m\d+s|s)\b/g, "Ns")
          .replace(/↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?/g, "↑N ↓N")
          .split("\n")
          .map((row) => row.trimEnd());
      const sessionEnv = (
        sessionHome: string,
        url: { baseUrl: string; chatUrl: string },
      ) => ({
        HOME: sessionHome,
        AI_GATEWAY_API_KEY: "fake-tui-streamed-words-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: url.baseUrl,
        FX_GATEWAY_CHAT_URL: url.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: url.chatUrl,
        FX_MODEL: MODEL,
      });
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const held = heldFakeGatewayFinalText();
      const streamGateway = startGateway(() => held.response);
      gateway = streamGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 40,
        stderrPath,
        env: sessionEnv(home, streamGateway),
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText(prompt);
      held.send(calibration);
      await session.waitForText("Calibration bold line.", TIMEOUT);
      held.send(openRun);
      // An open bold run renders its readable text in bold without exposing raw markers.
      const plainOpen = await session.waitForStableScrollback((value) => value.includes("Streaming bold"), 5_000, 300);
      expect(plainOpen).not.toContain("**");
      const escapedOpen = await session.captureFullScrollbackEscapes();
      const openCalibrationRow =
        escapedOpen.split("\n").find((row) => row.includes("Calibration")) ?? "";
      const openStreamedRow =
        escapedOpen.split("\n").find((row) => row.includes("Streaming")) ?? "";
      expect(sgrBeforeBold(openStreamedRow)).toBe(sgrBeforeBold(openCalibrationRow));

      held.send(closedRun);
      await session.waitForText("Streaming bold words", 5_000);

      const escapedMid = await session.captureFullScrollbackEscapes();
      const plainMid = await session.captureFullScrollback();
      expect(plainMid).not.toContain("**");
      const calibrationRow =
        escapedMid.split("\n").find((row) => row.includes("Calibration")) ?? "";
      const streamedRow =
        escapedMid.split("\n").find((row) => row.includes("Streaming")) ?? "";
      expect(sgrBeforeBold(calibrationRow)).toMatch(boldSgr);
      expect(sgrBeforeBold(streamedRow)).toBe(sgrBeforeBold(calibrationRow));

      held.send(streamedRest);
      await session.waitForText("words", TIMEOUT);
      await session.waitForText("code", TIMEOUT);
      const plainPartial = await session.captureFullScrollback();
      expect(plainPartial).not.toContain("**");
      expect(plainPartial).not.toContain("`");
      expect(
        plainPartial.split("\n").some((row) => row.trimStart().startsWith("| a")),
      ).toBe(false);

      held.send(ending);
      held.release("");
      await session.waitForText("Done.", TIMEOUT);
      await waitForScrollback(
        session,
        (value) => summaryRow.test(value),
        "turn summary after the streamed reply",
      );
      const streamed = await session.captureFullScrollback();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.kill();
      session = null;
      gateway?.stop();
      gateway = null;

      const onePieceHome = join(root, "one-piece-home");
      mkdirSync(join(onePieceHome, ".fx"), { recursive: true });
      writeFileSync(join(onePieceHome, ".fx", "settings.json"), "{}");
      const onePieceGateway = startGateway(() => fakeGatewayFinalText(fullReply));
      gateway = onePieceGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 40,
        stderrPath: join(root, "one-piece-stderr.log"),
        env: sessionEnv(onePieceHome, onePieceGateway),
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText(prompt);
      await session.waitForText("Done.", TIMEOUT);
      await waitForScrollback(
        session,
        (value) => summaryRow.test(value),
        "turn summary after the one-piece reply",
      );
      const onePiece = await session.captureFullScrollback();
      expect(rowsOf(streamed)).toEqual(rowsOf(onePiece));
    },
    TIMEOUT * 2,
  );

  test(
    "TUI shows partial words and bold words on an open line without waiting for finish",
    async () => {
      const heldEvents = () => {
        const encoder = new TextEncoder();
        let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
        let closed = false;
        const queued: string[] = [];
        const enqueue = (frame: string) => {
          if (closed) return;
          if (!controller) {
            queued.push(frame);
            return;
          }
          controller.enqueue(encoder.encode(frame));
        };
        const response = new Response(
          new ReadableStream<Uint8Array>({
            start(value) {
              controller = value;
              for (const frame of queued.splice(0)) controller.enqueue(encoder.encode(frame));
              if (closed) controller.close();
            },
            cancel() {
              closed = true;
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
        return {
          response,
          sendDelta(delta: string) {
            enqueue(`data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta })}\n\n`);
          },
          sendTextEnd() {
            enqueue(`data: ${JSON.stringify({ type: "text-end", id: "answer_1" })}\n\n`);
          },
          finish() {
            enqueue(
              `data: ${JSON.stringify({
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: { inputTokens: { total: 3 }, outputTokens: { total: 10 } },
              })}\n\ndata: [DONE]\n\n`,
            );
            if (!closed) {
              closed = true;
              controller?.close();
            }
          },
          dispose() {
            if (!closed) {
              closed = true;
              try {
                controller?.close();
              } catch {}
            }
          },
        };
      };

      const prompt = "Show live partial and bold words.";
      const plainTen = "I will check the project files before running the tests.";
      const boldTenRaw = "I will check the project files before running **the tests.**";
      const boldTenPlain = "I will check the project files before running the tests.";
      const fullReply = `reading\n\n${plainTen}\n\n${boldTenRaw}`;
      const boldSgr = /\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/;
      const sgrBefore = (row: string, needle: string) => {
        const at = row.indexOf(needle);
        return at < 0 ? "" : (row.slice(0, at).match(/(?:\x1b\[[0-9;]*m)+$/)?.[0] ?? "");
      };
      const summaryRow = /^\s*\d+(?:h\d+m\d+s|m\d+s|s) \(↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?\)\s*$/m;
      const normalizeRows = (text: string) =>
        text
          .replace(/\b\d+(?:h\d+m\d+s|m\d+s|s)\b/g, "Ns")
          .replace(/↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?/g, "↑N ↓N")
          .split("\n")
          .map((row) => row.trimEnd());
      const replyRows = (text: string) =>
        text
          .split("\n")
          .map((row) => row.trimEnd())
          .filter((row) => !/Generating|Working|Thinking/.test(row));

      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-open-words-")));
      const workspacePath = join(root, "workspace");
      mkdirSync(workspacePath, { recursive: true });
      const workspace = realpathSync(workspacePath);

      const startTurn = async (
        tag: string,
        width: number,
        height: number,
        replyFactory: () => Response,
      ) => {
        const home = join(root, `home-${tag}`);
        const stderrPath = join(root, `stderr-${tag}.log`);
        const tape = join(root, `frames-${tag}.fxtape`);
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), "{}");
        const gw = startGateway(replyFactory);
        gateway = gw;
        const active = await TmuxSession.create({
          cwd: workspace,
          width,
          height,
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-tui-open-words-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_RECORD: tape,
            FX_DEBUG_RECORD_SILENT_BANNER: "1",
            FX_SYNC_UPDATES: "1",
            FX_GATEWAY_BASE_URL: gw.baseUrl,
            FX_GATEWAY_CHAT_URL: gw.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
            FX_MODEL: MODEL,
          },
        });
        session = active;
        await active.waitForComposer(TIMEOUT);
        await active.sendText(prompt);
        return { active, gw, stderrPath, tape };
      };
      const stopTurn = async (active: TmuxSession, gw: { stop(): void }) => {
        await active.kill();
        session = null;
        gw.stop();
        gateway = null;
      };

      for (const size of [
        { label: "wide", width: 155, height: 79, resizeTo: { width: 80, height: 24 } },
        { label: "narrow", width: 80, height: 24, resizeTo: { width: 155, height: 79 } },
      ]) {
        const held = heldEvents();
        try {
          const streamed = await startTurn(size.label, size.width, size.height, () => held.response);

          // Partial word appears without waiting for a space, newline, or finish.
          held.sendDelta("read");
          const afterRead = await waitForScrollback(
            streamed.active,
            (value) => value.split("\n").some((line) => line.trimEnd() === "  read"),
            `${size.label}: partial word 'read' while held open`,
            5_000,
          );
          expect(afterRead).not.toContain("reading");

          held.sendDelta("ing");
          await waitForScrollback(
            streamed.active,
            (value) => value.split("\n").some((line) => line.trimEnd() === "  reading"),
            `${size.label}: completed word 'reading' while held open`,
            5_000,
          );

          // All ten plain words appear while held open.
          held.sendDelta(`\n\n${plainTen}`);
          await waitForScrollback(
            streamed.active,
            (value) => value.includes(plainTen),
            `${size.label}: ten plain words while held open`,
            5_000,
          );

          // All ten words with the last two bold appear while held open BEFORE text-end.
          held.sendDelta(`\n\n${boldTenRaw}`);
          const beforeTextEnd = await streamed.active.waitForStableScrollback(
            (value) => value.split(boldTenPlain).length - 1 === 2,
            5_000,
            250,
          );
          expect(beforeTextEnd).not.toContain("**");
          const beforeTextEndEscaped = await streamed.active.captureFullScrollbackEscapes();
          const beforeBoldRows = beforeTextEndEscaped.split("\n").filter((row) => row.includes("the tests."));
          expect(beforeBoldRows.length).toBe(2);
          expect(sgrBefore(beforeBoldRows[1]!, "the tests.")).toMatch(boldSgr);

          // The first paint of each paragraph must contain the entire delta.
          const replay = bunSpawnFxSync(["replay", streamed.tape, "--frames"], { stdout: "pipe", stderr: "pipe" });
          expect(replay.exitCode).toBe(0);
          const screens = new TextDecoder().decode(replay.stdout).split(/^--- frame \d+ .*$/m);
          for (const count of [1, 2]) {
            const first = screens.find((screen) => screen.split("I will").length - 1 === count);
            expect(first?.split(plainTen).length).toBe(count + 1);
          }

          // A separate text-end keeps the content unchanged and adds no extra paragraph.
          held.sendTextEnd();
          const afterTextEnd = await streamed.active.waitForStableScrollback(
            (value) => value.split(boldTenPlain).length - 1 === 2,
            5_000,
            250,
          );
          expect(afterTextEnd).not.toContain("**");
          expect(replyRows(afterTextEnd)).toEqual(replyRows(beforeTextEnd));
          const afterTextEndEscaped = await streamed.active.captureFullScrollbackEscapes();
          const afterBoldRows = afterTextEndEscaped.split("\n").filter((row) => row.includes("the tests."));
          expect(afterBoldRows).toEqual(beforeBoldRows);

          held.finish();
          await waitForScrollback(
            streamed.active,
            (value) => summaryRow.test(value),
            `${size.label}: turn summary after finish`,
          );

          // Resize after finish and compare text and bold styling against single delivery.
          await streamed.active.resizeWindow(size.resizeTo.width, size.resizeTo.height);
          const resizedPlain = await streamed.active.waitForStableScrollback(
            (value) => value.includes("reading") && summaryRow.test(value),
            5_000,
            250,
          );
          const resizedEscaped = await streamed.active.captureFullScrollbackEscapes();
          expect(readFileSync(streamed.stderrPath, "utf8")).toBe("");
          await stopTurn(streamed.active, streamed.gw);

          const single = await startTurn(
            `single-${size.label}`,
            size.resizeTo.width,
            size.resizeTo.height,
            () => fakeGatewayFinalText(fullReply),
          );
          await waitForScrollback(
            single.active,
            (value) => value.includes("reading") && summaryRow.test(value),
            `${size.label}: single delivery summary`,
          );
          const singlePlain = await single.active.captureFullScrollback();
          const singleEscaped = await single.active.captureFullScrollbackEscapes();
          expect(normalizeRows(resizedPlain)).toEqual(normalizeRows(singlePlain));

          const resizedBoldRow = resizedEscaped.split("\n").filter((row) => row.includes("the tests.")).at(-1) ?? "";
          const singleBoldRow = singleEscaped.split("\n").filter((row) => row.includes("the tests.")).at(-1) ?? "";
          expect(sgrBefore(resizedBoldRow, "the tests.")).toMatch(boldSgr);
          expect(sgrBefore(resizedBoldRow, "the tests.")).toBe(sgrBefore(singleBoldRow, "the tests."));

          await stopTurn(single.active, single.gw);
        } finally {
          held.dispose();
        }
      }
    },
    TIMEOUT * 3,
  );

  // A GFM row holds no newline, so models break a cell's line with `<br>`,
  // and GitHub draws a line break (google/gemini-4-neon wrote one in a table).
  test(
    "TUI breaks a table cell's line at <br> and shows no part of one while it streams",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-table-br-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const held = heldFakeGatewayFinalText();
      const streamGateway = startGateway(() => held.response);
      gateway = streamGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspacePath),
        width: 100,
        height: 40,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-tui-table-br-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: streamGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: streamGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: streamGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });
      const rows = (text: string) => text.split("\n").map((row) => row.trimEnd());
      const rowAfter = (text: string, marker: string) => {
        const all = rows(text);
        return all[all.findIndex((row) => row.includes(marker)) + 1] ?? "";
      };
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show the phases.");
      held.send(
        "A paragraph keeps <br> as text.\n\n" +
          "| Phase | Status |\n| --- | --- |\n" +
          "| two | all ABIs.<br>Running now |\n" +
          "| open | one<b",
      );
      // Hold blocks until closed: while the table is open mid-cell at `one<b`,
      // the prose paragraph renders, the footer shows table progress, and no
      // partial table row or `<b` is drawn.
      const open = await session.waitForPane(
        (value) => value.includes("A paragraph keeps <br> as text.") && value.includes("Writing table"),
        TIMEOUT,
      );
      expect(open).toContain("A paragraph keeps <br> as text.");
      expect(open).not.toContain("│ open");
      expect(open).not.toContain("one<b");

      held.send("r>two |\n| code | `a<br>b` |\n\nDone.\n");
      held.release("");
      await session.waitForText("Done.", TIMEOUT);
      const settled = await session.waitForStableScrollback((value) => value.includes("│ code"), 5_000, 300);
      expect(rowAfter(settled, "all ABIs.")).toMatch(/│\s+│ Running now\s+│$/);
      expect(rows(settled).find((row) => row.includes("│ open"))).toMatch(/│ open\s+│ one\s+│$/);
      expect(rowAfter(settled, "│ open")).toMatch(/│\s+│ two\s+│$/);
      expect(rows(settled).find((row) => row.includes("│ code"))).toMatch(/│ code\s+│ a<br>b\s+│$/);
      expect(rows(settled).filter((row) => row.includes("│") && !row.includes("│ code")).join("\n")).not.toContain("<");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test("progress is visible before the first tool and between tools when the plan changes", async () => {
    const opening = "I will check where the release notes live.";
    const update = "The index points to the archive. I will check it there.";
    const first: HoldState = { started: false, cancelled: false };
    const second: HoldState = { started: false, cancelled: false };
    const beforeRead = (hold: HoldState, text: string, path: string) => () => heldGatewayResponse(
      hold,
      [{ type: "text-delta", id: "progress", delta: `${text}\n\n` }],
      [
        { type: "tool-call", toolCallId: path, toolName: "read_file", input: { path } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ],
    );
    const { queuedGateway, stderrPath } = await launchRouteRecoveryTui("fx-progress-", [
      beforeRead(first, opening, "index.txt"),
      beforeRead(second, update, "archive.txt"),
      fakeGatewayFinalText("The release shipped on Monday."),
    ], { settings: { session_titles: false }, width: 100 });
    writeFileSync(join(root!, "workspace", "index.txt"), "See archive.txt");
    writeFileSync(join(root!, "workspace", "archive.txt"), "Shipped on Monday");
    try {
      await session!.sendText("When did the release ship?");
      await session!.waitForText(opening, TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(1);
      const base = parseGatewayRequest(queuedGateway.requests[0]!.body).prompt![0]!;
      expect(contentText(base.content)).toContain("Before the first tool call, always send one short update");
      expect(contentText(base.content)).toContain("When a finding changes the plan");
      first.release!();
      await session!.waitForText(update, TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(2);
      expect(queuedGateway.requests[1]!.body).toContain("See archive.txt");
      second.release!();
      await session!.waitForReplyAndTurnEnd("The release shipped on Monday.", TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(3);
      expect(queuedGateway.requests[2]!.body).toContain("Shipped on Monday");
      const text = await session!.captureFullScrollback();
      expect(text).toContain(opening);
      expect(text).toContain(update);
      expect(text.indexOf(opening)).toBeLessThan(text.indexOf(update));
      expect(text.indexOf(update)).toBeLessThan(text.indexOf("The release shipped on Monday."));
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      first.release?.();
      second.release?.();
    }
  }, TIMEOUT * 2);

  test(
    "assistant publishes a complete markdown block before the following tool",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-bounded-assistant-pacing-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const framesRoot = join(root, "replay-frames");
      const hold: HoldState = { started: false, cancelled: false };
      const renderedSentence =
        "PACING_STREAM_SENTENCE keeps smooth markdown visible before tool presentation begins.";
      const sourceSentence = renderedSentence.replace("smooth", "**smooth**");
      const toolMarker = "PACING_TOOL_BOUNDARY_DONE";
      const finalText = "PACING_STREAM_COMPLETE";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const queuedGateway = startFakeGateway([
        () =>
          heldGatewayResponse(
            hold,
            [{ type: "text-delta", id: "answer_1", delta: `${sourceSentence}\n\n` }],
            [
              { type: "tool-input-start", id: "pacing_tool", toolName: "shell" },
              {
                type: "tool-call",
                toolCallId: "pacing_tool",
                toolName: "shell",
                input: { request: {
                  action: "run",
                  yield_time_ms: 30_000,
                  timeout_ms: 10_000,
                  command: `printf ${toolMarker}`,
                } },
              },
              {
                type: "finish",
                finishReason: { unified: "tool-calls", raw: "tool-calls" },
              },
            ],
          ),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = queuedGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 120,
        height: 40,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-bounded-assistant-pacing-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Render markdown, then run the command.");
      await waitForCondition(
        () => queuedGateway.requests.length === 1 && hold.started,
        "held markdown response",
      );
      await session.waitForText(renderedSentence, TIMEOUT);
      hold.release?.();
      await session.waitForText(finalText, TIMEOUT);

      execFxSync(["replay", tapePath, "--frames-dir", framesRoot], {
        encoding: "utf8",
      });
      const grids = readdirSync(join(framesRoot, "frames"))
        .filter((name) => name.endsWith(".grid.txt"))
        .sort()
        .map((name) => readFileSync(join(framesRoot, "frames", name), "utf8"));
      const prefixLength = (grid: string): number => {
        const rows = grid.split("\n");
        for (let count = renderedSentence.length; count > 0; count -= 1) {
          if (rows.some((row) => row.startsWith(`|  ${renderedSentence.slice(0, count)}`))) {
            return count;
          }
        }
        return 0;
      };
      const prefixLengths = grids
        .map(prefixLength)
        .filter((count, index, values) => count > 0 && count !== values[index - 1]);
      const paragraphFrame = grids.findIndex((grid) => grid.includes(renderedSentence));
      const toolFrame = grids.findIndex((grid) => grid.includes(toolMarker));

      for (const grid of grids) {
        expect(grid).not.toContain("**");
        const prefixRow = grid
          .split("\n")
          .find((row) => row.startsWith("|  PACING_STREAM_SENTENCE"));
        if (prefixRow) {
          const visiblePrefix = prefixRow.slice(3).replace(/\|$/, "").trimEnd();
          expect(renderedSentence.startsWith(visiblePrefix)).toBe(true);
        }
      }
      expect(prefixLengths.length).toBeGreaterThan(0);
      for (let index = 1; index < prefixLengths.length; index += 1) {
        expect(prefixLengths[index]!).toBeGreaterThan(prefixLengths[index - 1]!);
      }
      expect(prefixLengths.at(-1)).toBe(renderedSentence.length);
      expect(paragraphFrame).toBeGreaterThanOrEqual(0);
      expect(toolFrame).toBeGreaterThanOrEqual(0);
      expect(paragraphFrame).toBeLessThan(toolFrame);
      expect(prefixLength(grids[toolFrame]!)).toBe(renderedSentence.length);
      expect(grids[toolFrame]!.indexOf(renderedSentence)).toBeLessThan(
        grids[toolFrame]!.indexOf(toolMarker),
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "streamed write payload keeps the activity row live",
    async () => {
      const hold: ToolPayloadHoldState = { started: false, cancelled: false };
      const nextStep: HoldState = { started: false, cancelled: false };
      const payloadPath = "payload-progress.md";
      // Preserve two substantial streamed input chunks for the live
      // activity-row assertions.
      const payloadContent = "staged tool payload content\n".repeat(64);
      const assistantText = "I will write the staged payload now.";
      const finalSentinel = "FX_TOOL_PAYLOAD_PROGRESS_COMPLETE";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-tool-payload-progress-",
        [
          () =>
            stagedToolPayloadResponse(
              hold,
              assistantText,
              payloadPath,
              payloadContent,
            ),
          () => heldGatewayResponse(nextStep, [], [
            { type: "text-delta", id: "answer_2", delta: finalSentinel },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: {
                inputTokens: { total: 8 },
                outputTokens: { total: 5 },
              },
            },
          ]),
        ],
      );

      await session!.sendText("Write the staged payload file.");
      const firstPayloadPane = await waitForScrollback(
        session!,
        (value) =>
          value.includes(assistantText) &&
          quietToolPayloadOutputTokens(value) !== null,
        "activity marker during the first tool payload chunk",
      );
      const firstOutputTokens = quietToolPayloadOutputTokens(firstPayloadPane)!;
      expect(queuedGateway.requests).toHaveLength(1);

      hold.sendMoreInput?.();
      const laterPayloadPane = await waitForScrollback(
        session!,
        (value) => {
          const outputTokens = quietToolPayloadOutputTokens(value);
          return outputTokens !== null && outputTokens > firstOutputTokens;
        },
        "increasing token progress during the tool payload",
      );
      expect(quietToolPayloadOutputTokens(laterPayloadPane)).toBeGreaterThan(
        firstOutputTokens,
      );

      hold.finish?.();
      await waitForCondition(
        () => queuedGateway.requests.length === 2 && nextStep.started,
        "next model step after tool completion",
      );
      // The step after the tool keeps Running until its model writes, so the
      // row does not flip Running, Working, Running between calls.
      const nextStepPane = await waitForScrollback(
        session!,
        (value) =>
          /• Running \(\d+(?:h\d+m\d+s|m\d+s|s)\) \(↑\d+(?:\.\d)?k? ↓\d+(?:\.\d)?k?\)/.test(
            value,
          ) && !value.includes(finalSentinel),
        "running activity during the next admitted model step",
      );
      expect(nextStepPane).not.toContain(finalSentinel);
      expect(nextStepPane).not.toMatch(/• Working \(/);
      nextStep.release?.();
      await session!.waitForText(finalSentinel, TIMEOUT);
      expect(queuedGateway.classifierRequests).toHaveLength(0);
      const writtenPath = join(root!, "workspace", payloadPath);
      await waitForCondition(
        () => existsSync(writtenPath),
        "staged payload file",
      );
      expect(readFileSync(writtenPath, "utf8")).toBe(payloadContent);
      expect(queuedGateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  for (const scenario of [
    {
      name: "a streaming read shows its pending file as soon as the path arrives",
      tool: "read_file",
      held: '{"path":"a.md"',
      rest: "}",
      input: { path: "a.md" },
      whileHeld: "● Preparing to read a.md",
      done: "● Read a.md",
    },
    {
      name: "a streaming search shows no row until its pattern arrives",
      tool: "grep_files",
      held: '{"pat',
      rest: 'tern":"alpha"}',
      input: { pattern: "alpha" },
      whileHeld: null,
      done: "● Searched alpha",
    },
    {
      // Whole arguments name the call, though no catalog holds the name.
      name: "a streaming toolbox open of a name fx doesn't hold shows its row once its arguments are whole",
      tool: "toolbox",
      held: '{"open":"nope-skill"}',
      rest: "",
      input: { open: "nope-skill" },
      whileHeld: "● Preparing to open nope-skill",
      done: "● Couldn't",
    },
  ]) {
    test(
      scenario.name,
      async () => {
        const finalSentinel = "FX_NAMED_ROW_DONE";
        const encoder = new TextEncoder();
        let timer: ReturnType<typeof setInterval> | undefined;
        let heartbeats = 0;
        let sendRest: (() => void) | undefined;
        await launchRouteRecoveryTui("fx-named-row-", [
          () =>
            new Response(
              new ReadableStream<Uint8Array>({
                start(controller) {
                  const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
                  send({ type: "tool-input-start", id: "call_named", toolName: scenario.tool });
                  send({ type: "tool-input-delta", id: "call_named", delta: scenario.held });
                  // The stream holds here, as a slow model's would.
                  timer = setInterval(() => {
                    controller.enqueue(encoder.encode(": hold\n\n"));
                    heartbeats += 1;
                  }, 50);
                  sendRest = () => {
                    clearInterval(timer);
                    send({ type: "tool-input-delta", id: "call_named", delta: scenario.rest });
                    send({ type: "tool-input-end", id: "call_named" });
                    send({ type: "tool-call", toolCallId: "call_named", toolName: scenario.tool, input: scenario.input });
                    send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
                    controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                    controller.close();
                  };
                },
                cancel() {
                  clearInterval(timer);
                },
              }),
              { headers: { "content-type": "text/event-stream" } },
            ),
          () => fakeGatewayFinalText(finalSentinel),
        ]);
        writeFileSync(join(root!, "workspace", "a.md"), "alpha\n");
        await session!.sendText("Do the step.");
        const toolRows = (pane: string) =>
          pane
            .split("\n")
            .map((line) => line.trim())
            .filter((line) => /^(●|├|└) /.test(line));
        // No frame shows a row that names nothing, such as a bare
        // "● Searching".
        const bare = /^(●|├|└) [A-Z][a-z]+$/;
        const held: string[][] = [];
        if (scenario.whileHeld) await session!.waitForText(scenario.whileHeld, TIMEOUT);
        // A call whose target has not arrived has no row at all.
        else expect(toolRows(await session!.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT))).toEqual([]);
        for (let frame = 0; frame < 20; frame += 1) {
          const seen = heartbeats;
          await waitForCondition(() => heartbeats > seen, "a heartbeat of the held named-row call");
          held.push(toolRows(await session!.capturePane()));
        }
        for (const rows of held) {
          expect(rows.filter((row) => bare.test(row))).toEqual([]);
          expect(rows).toEqual(scenario.whileHeld ? [scenario.whileHeld] : []);
        }
        sendRest?.();
        await session!.waitForText(finalSentinel, TIMEOUT);
        const after = toolRows(await session!.capturePane());
        expect(after.filter((row) => bare.test(row))).toEqual([]);
        expect(after.some((row) => row.startsWith(scenario.done))).toBe(true);
      },
      TIMEOUT * 2,
    );
  }

  test(
    "a streaming read names no file after a closer of the wrong kind, and a control names its file",
    async () => {
      const bad: HeldRead = { started: false, heartbeats: 0 };
      const control: HeldRead = { started: false, heartbeats: 0 };
      const badSentinel = "FX_WRONG_CLOSER_DONE";
      const controlSentinel = "FX_WRONG_CLOSER_CONTROL_DONE";
      const { stderrPath } = await launchRouteRecoveryTui("fx-wrong-closer-read-", [
        () =>
          heldReadResponse(bad, "call_bad", '{"a":[1},"path":"notes.txt"', (send) => {
            send({ type: "tool-input-delta", id: "call_bad", delta: "}" });
            send({ type: "tool-input-end", id: "call_bad" });
            send({ type: "text-start", id: "t_bad" });
            send({ type: "text-delta", id: "t_bad", delta: badSentinel });
            send({ type: "text-end", id: "t_bad" });
            send({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
          }),
        () =>
          heldReadResponse(control, "call_control", '{"path":"notes.txt"', (send) => {
            send({ type: "tool-input-delta", id: "call_control", delta: "}" });
            send({ type: "tool-input-end", id: "call_control" });
            send({
              type: "tool-call",
              toolCallId: "call_control",
              toolName: "read_file",
              input: { path: "notes.txt" },
            });
            send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          }),
        () => fakeGatewayFinalText(controlSentinel),
      ]);
      writeFileSync(join(root!, "workspace", "notes.txt"), "alpha\n");

      // Nothing names the file while the malformed read's arguments are held:
      // fx shows no row for the call. One frame after each of 16 heartbeats.
      await session!.sendText("Read the notes.");
      await waitForCondition(() => bad.started, "the held malformed read");
      for (let frame = 0; frame < 16; frame += 1) {
        const seen = bad.heartbeats;
        await waitForCondition(() => bad.heartbeats > seen, "a heartbeat of the held malformed read");
        expect(await session!.capturePane()).not.toContain("notes.txt");
      }
      bad.release?.();
      await session!.waitForReplyAndTurnEnd(badSentinel, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);

      // The control's pending row names the file once its path is complete.
      await session!.sendText("Read the notes again.");
      await waitForCondition(() => control.started, "the held control read");
      await session!.waitForText("● Preparing to read notes.txt", TIMEOUT);
      control.release?.();
      await session!.waitForReplyAndTurnEnd(controlSentinel, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a streaming toolbox call's row names what it runs before its arguments end",
    async () => {
      const finalSentinel = "FX_TOOLBOX_STREAMED_LABEL_COMPLETE";
      const encoder = new TextEncoder();
      let timer: ReturnType<typeof setInterval> | undefined;
      let sendRest: (() => void) | undefined;
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-toolbox-streamed-label-",
        [
          () =>
            new Response(
              new ReadableStream<Uint8Array>({
                start(controller) {
                  const send = (event: object) =>
                    controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
                  send({ type: "tool-input-start", id: "toolbox_run", toolName: "toolbox" });
                  send({ type: "tool-input-delta", id: "toolbox_run", delta: '{"run":"glob_files",' });
                  send({ type: "tool-input-delta", id: "toolbox_run", delta: '"arguments":{"pattern":"*.md"' });
                  timer = setInterval(() => controller.enqueue(encoder.encode(": hold-toolbox-arguments\n\n")), 50);
                  sendRest = () => {
                    clearInterval(timer);
                    send({ type: "tool-input-delta", id: "toolbox_run", delta: "}}" });
                    send({ type: "tool-input-end", id: "toolbox_run" });
                    send({
                      type: "tool-call",
                      toolCallId: "toolbox_run",
                      toolName: "toolbox",
                      input: { run: "glob_files", arguments: { pattern: "*.md" } },
                    });
                    send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
                    controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                    controller.close();
                  };
                },
                cancel() {
                  clearInterval(timer);
                },
              }),
              { headers: { "content-type": "text/event-stream" } },
            ),
          () => fakeGatewayFinalText(finalSentinel),
        ],
      );

      await session!.sendText("Find the markdown files.");
      // The tool's name and its pattern are in and the rest of the
      // arguments are not, so the pending row reads as a direct glob_files
      // call without claiming execution before finish.
      const streaming = await waitForScrollback(
        session!,
        (value) => value.includes("● Preparing to match *.md"),
        "the toolbox row reading as its pending tool while its arguments stream in",
      );
      expect(streaming).not.toContain("Running glob_files");
      expect(streaming).not.toContain("Using");
      expect(streaming).not.toContain("Matching *.md");
      expect(queuedGateway.requests).toHaveLength(1);

      sendRest?.();
      await session!.waitForText(finalSentinel, TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a toolbox run of a built-in tool reads as a direct call of it, live and after resume",
    async () => {
      const finalSentinel = "FX_TOOLBOX_RUN_VERBS_COMPLETE";
      // web_fetch refuses this address, and web_search has no provider in
      // this profile, so both runs fail; read_file completes.
      const url = "http://127.0.0.1/page";
      const query = "zig release notes";
      const encoder = new TextEncoder();
      let timer: ReturnType<typeof setInterval> | undefined;
      let sendTarget: (() => void) | undefined;
      let sendRest: (() => void) | undefined;
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-toolbox-run-verbs-",
        [
          () =>
            new Response(
              new ReadableStream<Uint8Array>({
                start(controller) {
                  const send = (event: object) =>
                    controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
                  send({ type: "tool-input-start", id: "toolbox_fetch", toolName: "toolbox" });
                  send({ type: "tool-input-delta", id: "toolbox_fetch", delta: '{"run":"web_fetch",' });
                  timer = setInterval(() => controller.enqueue(encoder.encode(": hold-toolbox-arguments\n\n")), 50);
                  sendTarget = () => {
                    send({ type: "tool-input-delta", id: "toolbox_fetch", delta: `"arguments":{"url":"${url}"` });
                  };
                  sendRest = () => {
                    clearInterval(timer);
                    send({ type: "tool-input-delta", id: "toolbox_fetch", delta: "}}" });
                    send({ type: "tool-input-end", id: "toolbox_fetch" });
                    send({
                      type: "tool-call",
                      toolCallId: "toolbox_fetch",
                      toolName: "toolbox",
                      input: { run: "web_fetch", arguments: { url } },
                    });
                    send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
                    controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                    controller.close();
                  };
                },
                cancel() {
                  clearInterval(timer);
                },
              }),
              { headers: { "content-type": "text/event-stream" } },
            ),
          // Its arguments stream in, so its failure settles its streamed row.
          fakeGatewaySse([
            { type: "tool-input-start", id: "toolbox_search", toolName: "toolbox" },
            { type: "tool-input-delta", id: "toolbox_search", delta: '{"run":"web_search",' },
            { type: "tool-input-delta", id: "toolbox_search", delta: `"arguments":{"query":"${query}"}}` },
            { type: "tool-input-end", id: "toolbox_search" },
            { type: "tool-call", toolCallId: "toolbox_search", toolName: "toolbox", input: { run: "web_search", arguments: { query } } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]),
          fakeGatewayToolCall("toolbox_read", "toolbox", { run: "read_file", arguments: { path: "notes.txt" } }),
          () => fakeGatewayFinalText(finalSentinel),
        ],
      );
      writeFileSync(join(root!, "workspace", "notes.txt"), "toolbox run notes\n");

      await session!.sendText("Fetch the page, search the web, and read the notes.");
      // Only the run's tool is in, not its page, so the run has no row yet
      // and claims nothing before finish.
      const unnamed = await session!.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT);
      expect(toolRowLines(unnamed)).toEqual([]);
      expect(unnamed).not.toContain("Preparing to fetch");
      expect(unnamed).not.toContain("Running web_fetch");
      expect(unnamed).not.toContain("Fetching");
      // Its url is in and the rest of its arguments are not, so the pending
      // row names web_fetch's page and host without claiming execution.
      sendTarget?.();
      const named = await waitForScrollback(
        session!,
        (value) => value.includes("● Preparing to fetch page · 127.0.0.1"),
        "the toolbox run's pending row naming web_fetch's page while its arguments stream in",
      );
      expect(named).not.toContain("Running web_fetch");
      expect(named).not.toContain("Fetching");
      expect(queuedGateway.requests).toHaveLength(1);

      sendRest?.();
      await session!.waitForText(finalSentinel, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      // The group counts the runs as the reads they are.
      const expectDirectRows = (scrollback: string) => {
        expect(scrollback).toContain("● Read a file");
        expect(scrollback).toContain("Couldn't fetch page · 127.0.0.1");
        expect(scrollback).not.toContain(`fetch ${url}`);
        expect(scrollback).toContain(`Couldn't search ${query}`);
        expect(scrollback).toContain("Read notes.txt");
        expect(scrollback).toContain("Explored 1 file");
        for (const toolboxWords of ["Couldn't use", "Couldn't run", "Running web", "Ran read_file", "Used toolbox", "Wrote a file", "file changed"]) {
          expect(scrollback).not.toContain(toolboxWords);
        }
      };
      expectDirectRows(await session!.captureFullScrollback());
      expect(queuedGateway.requests).toHaveLength(4);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      const resumedStderr = join(root!, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: join(root!, "workspace"),
        width: 72,
        height: 24,
        minimumHistoryLines: 200,
        stderrPath: resumedStderr,
        env: {
          HOME: join(root!, "home"),
          AI_GATEWAY_API_KEY: "fake-route-recovery-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: MODEL,
        },
      });
      await session.waitForComposer(TIMEOUT);
      // The saved rows read as the live ones did.
      const resumed = await waitForScrollback(
        session,
        (value) => value.includes(finalSentinel),
        "the resumed session's saved rows",
      );
      expectDirectRows(resumed);
      expect(queuedGateway.requests).toHaveLength(4);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a subagent call updates its existing row as its arguments and result arrive",
    async () => {
      const finalSentinel = "FX_SUBAGENT_PENDING_ROW_COMPLETE";
      const encoder = new TextEncoder();
      let timer: ReturnType<typeof setInterval> | undefined;
      let heartbeats = 0;
      let sendRest: (() => void) | undefined;
      let sendFinish: (() => void) | undefined;
      const startSecond = Promise.withResolvers<void>();
      const { stderrPath } = await launchRouteRecoveryTui("fx-tui-subagent-pending-row-", [
        () => fakeGatewayToolCall("status_first", "subagent", { action: "status" }),
        () => startSecond.promise.then(() =>
          new Response(
            new ReadableStream<Uint8Array>({
              start(controller) {
                const send = (event: object) =>
                  controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
                send({ type: "tool-input-start", id: "status_second", toolName: "subagent" });
                send({ type: "tool-input-delta", id: "status_second", delta: '{"act' });
                timer = setInterval(() => {
                  controller.enqueue(encoder.encode(": hold-subagent-arguments\n\n"));
                  heartbeats += 1;
                }, 50);
                sendRest = () => {
                  clearInterval(timer);
                  send({ type: "tool-input-delta", id: "status_second", delta: 'ion":"status"}' });
                  send({ type: "tool-input-end", id: "status_second" });
                  send({ type: "tool-call", toolCallId: "status_second", toolName: "subagent", input: { action: "status" } });
                  timer = setInterval(() => {
                    controller.enqueue(encoder.encode(": hold-after-tool-call\n\n"));
                    heartbeats += 1;
                  }, 50);
                };
                sendFinish = () => {
                  clearInterval(timer);
                  send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
                  controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                  controller.close();
                };
              },
              cancel() {
                clearInterval(timer);
              },
            }),
            { headers: { "content-type": "text/event-stream" } },
          )),
        () => fakeGatewayFinalText(finalSentinel),
      ]);
      const treeRows = (pane: string) =>
        pane.split("\n").map((line) => line.trim()).filter((line) => /^(●|├|└) /.test(line));
      await session!.sendText("Check the subagents twice.");
      // While its arguments are partial the second call has no row and the
      // group does not count it. Once they are whole it updates the existing
      // row, then folds with the first once it finishes, matching resume.
      const frames: string[][] = [];
      await waitForScrollback(session!, (value) => value.includes("Checked subagents"), "the first status row");
      startSecond.resolve();
      await waitForCondition(() => heartbeats > 0, "the held second status call");
      const unnamed = await session!.waitForSteadyPane((pane) => treeRows(pane).length > 0, TIMEOUT);
      expect(treeRows(unnamed)).toEqual(["● Checked subagents"]);
      for (let i = 0; i < 15; i += 1) {
        const seen = heartbeats;
        await waitForCondition(() => heartbeats > seen, "a heartbeat of the held subagent arguments");
        frames.push(treeRows(await session!.capturePane()));
      }
      const beforeRest = frames.length;
      sendRest?.();
      await waitForScrollback(session!, (value) => value.includes("Preparing a subagent request · 1 completed"), "the subagent row once its arguments are whole");
      const firstPending = frames.length;
      // The arguments are complete but the call has not run yet.
      for (let i = 0; i < 15; i += 1) {
        const seen = heartbeats;
        await waitForCondition(() => heartbeats > seen, "a heartbeat of the held subagent call after its tool call");
        frames.push(treeRows(await session!.capturePane()));
      }
      const beforeFinish = frames.length;
      sendFinish?.();
      for (let i = 0; i < 200; i += 1) {
        const pane = await session!.capturePane();
        frames.push(treeRows(pane));
        if (pane.includes(finalSentinel)) break;
        await new Promise((resolve) => setTimeout(resolve, 30));
      }
      for (const frame of frames) expect(frame.some((row) => row.includes("Managing"))).toBe(false);
      for (const frame of frames.slice(0, beforeRest)) expect(frame).toEqual(["● Checked subagents"]);
      for (const frame of frames.slice(firstPending, beforeFinish)) {
        expect(frame).toEqual(["● Preparing a subagent request · 1 completed"]);
        expect(frame.some((row) => row.includes("Checking"))).toBe(false);
      }
      const last = frames[frames.length - 1];
      expect(last).toEqual(["● Checked subagents"]);
      await session!.sendKeys("C-o");
      const full = await session!.waitForAllText(["esc close · pgup/pgdn scroll", finalSentinel], TIMEOUT);
      expect(countOccurrences(full, "● checked subagents")).toBe(2);
      await session!.sendKeys("C-o");
      await session!.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "follow-up input counter excludes retained context and provider input usage",
    async () => {
      const firstFinal = `FIRST_TURN_CONTEXT_COMPLETE ${"retained assistant context ".repeat(128)}`;
      const followupFinal = "FOLLOWUP_INPUT_COUNTER_COMPLETE";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-followup-input-counter-",
        [
          fakeGatewayFinalTextWithUsage(firstFinal, 30_000, 600),
          fakeGatewayFinalTextWithUsage(followupFinal, 16_000, 5),
        ],
      );

      await session!.sendText("Seed retained context for the follow-up.");
      await waitForScrollback(
        session!,
        (value) =>
          value.includes("FIRST_TURN_CONTEXT_COMPLETE") &&
          TURN_SUMMARY_WITH_TOKENS.test(value),
        "first turn summary",
      );

      await session!.sendText("open it for me");
      const followupScrollback = await waitForScrollback(
        session!,
        (value) =>
          value.includes(followupFinal) &&
          / {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m) \(↑4 ↓5\)/.test(
            value,
          ),
        "follow-up submitted input summary",
      );

      expect(queuedGateway.requests).toHaveLength(2);
      expect(queuedGateway.requests[1].body).toContain(
        "FIRST_TURN_CONTEXT_COMPLETE",
      );
      expect(followupScrollback).not.toContain("(↑16k ↓5)");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "agent-owned HTTP retry renders the final token counter without markers",
    async () => {
      const finalText = "Internal retry token counter completed.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-live-token-counter-retry-",
        [
          new Response(
            JSON.stringify({ error: { message: "temporarily unavailable" } }),
            {
              status: 503,
              headers: { "content-type": "application/json" },
            },
          ),
          fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Exercise an internal Gateway retry.");
      await session!.waitForText(finalText, TIMEOUT);
      const scrollback = await waitForScrollback(
        session!,
        (value) =>
          value.includes(finalText) &&
          / {2}(?:\d+s|\d+m \d+s|\d+h \d{2}m) \(↑9 ↓5\)/.test(
            value,
          ),
        "summary after an ambiguous internal retry",
      );

      expect(queuedGateway.requests).toHaveLength(2);
      expect(scrollback).toContain(finalText);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "HTTP restricted provider error shows its reason while fx waits for the user",
    async () => {
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-http-403-",
        [restrictedProviderResponse()],
      );

      await session!.sendText("Trigger restricted provider.");
      // The reason goes to the transcript; the status line says what to do.
      await session!.waitForText("! Your team has restricted access to this provider.", TIMEOUT);
      await session!.waitForText("The provider rejected this request · press esc", TIMEOUT);
      await session!.sendKeys("Escape");
      await session!.waitForPane(
        (pane) => !pane.includes("The provider rejected this request"),
        TIMEOUT,
      );
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests.length).toBe(1);
      const restrictedNotice = "! Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer";
      const flatScrollback = scrollback.replace(/\s+/g, " ");
      expect(countOccurrences(flatScrollback, restrictedNotice)).toBe(1);
      expect(scrollback).not.toContain("API access denied");
      expect(scrollback).not.toContain('{"error"');
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "post-tool HTTP 503 omits empty assistant from follow-up",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-empty-assistant-history-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);
      const finalText = "Follow-up accepted after HTTP 503.";

      let responseIndex = 0;
      let queuedGateway: ReturnType<typeof startDynamicFakeGateway>;
      queuedGateway = startDynamicFakeGateway(() => {
        responseIndex += 1;
        if (responseIndex === 1) {
          return fakeGatewayToolCall("list_1", "glob_files", { pattern: "*", path: "." });
        }
        if (responseIndex >= 2 && responseIndex <= 11) {
          // A 1s hint keeps the ten-failure chain inside the test budget now
          // that a zero hint falls back to real backoff.
          return new Response(
            JSON.stringify({ error: { message: "route temporarily unavailable" } }),
            {
              status: 503,
              headers: {
                "content-type": "application/json",
                "retry-after": "1",
              },
            },
          );
        }
        if (responseIndex === 12) {
          if (hasEmptyStandaloneAssistant(queuedGateway.requests.at(-1)!.body)) {
            return new Response(
              JSON.stringify({
                error: {
                  message:
                    "Invalid request: the message with role 'assistant' must not be empty",
                },
              }),
              {
                status: 400,
                headers: { "content-type": "application/json" },
              },
            );
          }
          return fakeGatewayFinalText(finalText);
        }
        return new Response("unexpected request", { status: 500 });
      }, {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = queuedGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 105,
        height: 32,
        minimumHistoryLines: 200,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-empty-assistant-history-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("List the current directory, then summarize it.");
      // The ten 503s retry autonomously; the follow-up request happens on its
      // own with no pause and no slash command.
      await waitForCondition(
        () => queuedGateway.requests.length === 12,
        "autonomous recovery follow-up request",
      );

      const followUpBody = queuedGateway.requests[11]!.body;
      expect(hasEmptyStandaloneAssistant(followUpBody)).toBe(false);
      await session.waitForText(finalText, TIMEOUT);
      const followUp = JSON.parse(followUpBody) as {
        prompt: Array<{ content?: unknown }>;
      };
      const parts = followUp.prompt.flatMap((message) =>
        Array.isArray(message.content)
          ? message.content as Array<Record<string, unknown>>
          : []
      );
      const finalScrollback = await session.captureFullScrollback();

      expect(parts).toContainEqual(expect.objectContaining({
        type: "tool-call",
        toolCallId: "list_1",
      }));
      expect(parts).toContainEqual(expect.objectContaining({
        type: "tool-result",
        toolCallId: "list_1",
      }));
      expect(finalScrollback).toContain(finalText);
      expect(finalScrollback).not.toContain("HTTP 400");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "provider route recovery counts down, keeps the retry status over a silent resend, and Ctrl+O shows the retry and the recovery",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-route-recovery-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const finalText = "TUI route recovery completed.";
      // The resend stays silent until the test has watched it for longer
      // than fx's old two-second hand-off to the thinking row.
      let answerResend!: () => void;
      const resendAnswered = new Promise<void>((resolve) => {
        answerResend = resolve;
      });
      const queuedGateway = startFakeGateway([
        retryAfterUnavailable(4),
        async () => {
          await resendAnswered;
          return fakeGatewayFinalText(finalText);
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = queuedGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 72,
        height: 24,
        minimumHistoryLines: 200,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-route-recovery-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Recover from provider route failure.");
      // The module's own countdown, refreshed once a second.
      await session.waitForText("⚠ Gateway error · in 4s (try 2)", TIMEOUT);
      await session.waitForText("· in 3s (try 2)", TIMEOUT);
      await session.waitForText("· in 2s (try 2)", TIMEOUT);
      await session.waitForText("· in 1s (try 2)", TIMEOUT);
      await waitForCondition(
        () => queuedGateway.requests.length === 2,
        "silent-head retry request",
      );
      // The gateway sends no headers while a model thinks, so the resend is
      // silent. For all of it, the status row says the request is a retry,
      // in the thinking row's place, and never plain "Thinking". Nothing
      // else on screen changes, yet its bullet blinks once a second, like
      // the thinking row's, so the row never looks stuck.
      const retryRow = /^(•| ) (?:Connecting|Sending|Waiting for reply) \((?:\d+m )?\d+s\) · try 2$/;
      await session.waitForPane((pane) => pane.split("\n").some((row) => retryRow.test(row.trimEnd())), TIMEOUT);
      const silentUntil = Date.now() + 5_000;
      let silentFrames = 0;
      let bulletFlips = 0;
      let lastBullet: string | undefined;
      while (Date.now() < silentUntil) {
        const pane = await session.capturePane();
        expect(pane).not.toContain("Thinking");
        const matches = pane.split("\n").map((row) => retryRow.exec(row.trimEnd())).filter((match) => match !== null);
        expect(matches).toHaveLength(1);
        const bullet = matches[0]![1];
        if (lastBullet !== undefined && bullet !== lastBullet) bulletFlips += 1;
        lastBullet = bullet;
        silentFrames += 1;
      }
      expect(silentFrames).toBeGreaterThan(5);
      // Ten flips in five seconds; a slow capture can miss a few.
      expect(bulletFlips).toBeGreaterThanOrEqual(4);
      expect(queuedGateway.requests.length).toBe(2);

      await session.resizeWindow(28, 24);
      // A narrow row wraps the status onto a second row.
      const narrowPane = await session.capturePane();
      expect(narrowPane).toMatch(/^(?:•| ) Waiting for reply \((?:\d+m )?\d+s\)(?: ·\n  |\n  · )try 2$/m);
      expect(narrowPane).not.toContain("Thinking");
      await session.resizeWindow(72, 24);

      answerResend();
      const scrollback = await waitForScrollback(
        session,
        (candidate) => candidate.includes(finalText) && TURN_SUMMARY_WITH_TOKENS.test(candidate),
        "completed route recovery summary",
        TIMEOUT * 2,
      );
      expect(queuedGateway.requests.length).toBe(2);
      expect(scrollback).not.toContain("System");
      expect(scrollback).not.toContain("Attempt 1 failed. Retrying route.");
      // The status row never becomes transcript.
      expect(scrollback).not.toContain("Gateway error ·");
      expect(scrollback).toMatch(TURN_SUMMARY_WITH_TOKENS);
      expect(scrollback).toContain(finalText);

      // Ctrl+O shows the failure as retried, not as a final error, in the
      // status row's words, with the failure's kind after the model, and
      // the call that answered as the try that recovered. A wide window
      // keeps each record on its own rows.
      await session.resizeWindow(110, 24);
      await session.sendKeys("C-o");
      const full = await session.waitForAllText(["recovered on try 2", "Gateway error · retrying (try 2)", "server asked to wait 4 s"], TIMEOUT);
      const rows = full.split("\n").map((row) => row.trimEnd());
      expect(full).not.toContain("Error ·");
      expect(rows.filter((row) => /^  \d\d:\d\d:\d\d · Gateway error · retrying \(try 2\)$/.test(row))).toHaveLength(1);
      expect(rows.filter((row) => row === "    gateway · gpt-5.5 · unavailable · server asked to wait 4 s")).toHaveLength(1);
      expect(rows.filter((row) => /^  \d\d:\d\d:\d\d · gpt-5\.5 · \d+\.\d s · in \d+ · out \d+ · recovered on try 2$/.test(row))).toHaveLength(1);
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "content filter resends three times, then waits for the user and one Esc ends the turn",
    async () => {
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-content-filter-",
        Array.from({ length: 4 }, () => contentFilterResponse()),
      );

      await session!.sendText("Trigger content filter.");
      // Both the full and the short question end in "rephrase".
      await session!.waitForText("rephrase", TIMEOUT);
      // The question came after three automatic resends.
      expect(queuedGateway.requests.length).toBe(4);
      // A request that waits for the user ends on one Esc, not two.
      await session!.sendKeys("Escape");
      await session!.waitForPane(
        (pane) => !pane.includes("Blocked by the content filter"),
        TIMEOUT,
      );
      await session!.waitForComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests.length).toBe(4);
      expect(scrollback).not.toContain("Try again later");
      expect(scrollback).not.toContain("Request failed");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test("the terminal shows the provider's explanation while waiting on a refused turn", async () => {
    const explanation = "This example was declined by the provider.";
    const { queuedGateway } = await launchRouteRecoveryTui(
      "fx-tui-refusal-explanation-",
      Array.from({ length: 4 }, () => () => fakeGatewaySse([{
        type: "finish",
        finishReason: { unified: "content-filter", raw: "refusal" },
        providerMetadata: { anthropic: { stopDetails: { type: "refusal", explanation } } },
      }])),
    );
    await session!.sendText("Test the refusal message.");
    await session!.waitForPane((pane) => pane.includes("rephrase") && pane.includes(explanation), TIMEOUT);
    expect(queuedGateway.requests).toHaveLength(4);
    await session!.sendKeys("Escape");
    await session!.waitForComposer(TIMEOUT);
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable()).each([
    ["null ok 100x24", null, true, 100, 24],
    ["null ok 48x24", null, true, 48, 24],
    ["null fail 100x24", null, false, 100, 24],
    ["null fail 48x24", null, false, 48, 24],
    ["cyber ok 100x24", "cyber", true, 100, 24],
    ["cyber fail 100x24", "cyber", false, 100, 24],
  ] as const)(
    "Opus refusal cascade shows notice only when answered and keeps waiting line above input box (%s)",
    async (_label, category, succeeds, width, height) => {
      const o56 = "anthropic/claude-opus-5.6";
      const o55 = "anthropic/claude-opus-5.5";
      const o5 = "anthropic/claude-opus-5";
      const o48 = "anthropic/claude-opus-4.8";
      const direct = category === "cyber";
      const cascade = direct ? [o56, o56, o48] : [o56, o56, o55, o5, o48];
      const notice = "» Opus 5.6 refused this. fx uses Opus 4.8 for this turn.";
      const expl = "All fallback models declined this request.";
      const ref = (explanation?: string) => () => fakeGatewaySse([{
        type: "finish",
        finishReason: { unified: "content-filter", raw: "refusal" },
        providerMetadata: { anthropic: { stopDetails: { type: "refusal", category, ...(explanation ? { explanation } : {}) } } },
      }]);
      const { queuedGateway, tracePath } = await launchRouteRecoveryTui(
        "fx-tui-opus-refusal-",
        succeeds
          ? [...Array.from({ length: direct ? 2 : 4 }, () => ref()), fakeGatewayFinalText("TUI_48_OK"), fakeGatewayFinalText("TUI_56_NEXT")]
          : Array.from({ length: 5 }, (_, i) => (i >= (direct ? 2 : 4) ? ref(expl) : ref())),
        { model: o56, models: [o56, o55, o5, o48].map((id) => ({ id, type: "language", tags: ["tool-use"] })), width, height, traceScopes: "agent,recovery,gateway,stream" },
      );
      await session!.sendText("Trigger Opus refusal.");
      const norm = (s: string) => s.replace(/\s+/g, " ");
      if (succeeds) {
        await session!.waitForReplyAndTurnEnd("TUI_48_OK", TIMEOUT);
        await session!.sendText("Second turn.");
        await session!.waitForReplyAndTurnEnd("TUI_56_NEXT", TIMEOUT);
        expect(queuedGateway.requests.map((r) => r.headers.get("ai-language-model-id"))).toEqual([...cascade, o56]);
        const scroll = await session!.captureFullScrollback();
        expect(norm(scroll).split(notice).length - 1).toBe(1);
        if (width >= 100) expect(scroll.split("\n").filter((l) => l.trimEnd() === notice)).toHaveLength(1);
        expect(scroll).not.toContain("· trying Opus");
      } else {
        await session!.waitForPane((p) => norm(p).includes("rephrase") && norm(p).includes(expl), TIMEOUT);
        const pane = await session!.capturePane();
        const scroll = await session!.captureFullScrollback();
        expect(norm(pane)).not.toContain("» Opus");
        expect(norm(scroll)).not.toContain("» Opus");
        expect(norm(scroll)).not.toContain("refused this. fx uses Opus");
        const lines = pane.split("\n").map((l) => l.trimEnd());
        const waitIdx = lines.findIndex((l) => l.startsWith("⚠ "));
        const borderIdx = lines.findIndex((l, i) => i > waitIdx && (isComposerLine(l) || /^[╭┌─┃]/.test(l)));
        expect(waitIdx).toBeGreaterThanOrEqual(0);
        expect(waitIdx).toBeLessThan(borderIdx);
        expect(lines.some((l) => l.startsWith("! "))).toBe(true);
        const afterWait = lines.slice(waitIdx + 1, borderIdx).filter((l) => l.trim() !== "");
        expect(afterWait.every((l) => !/^[!⚠»✗]/.test(l.trimStart()))).toBe(true);
        if (width >= 100) expect(afterWait).toHaveLength(0);
        expect(pane.toLowerCase()).toContain("opus 5.6");
        expect(queuedGateway.requests.map((r) => r.headers.get("ai-language-model-id"))).toEqual(cascade);
        await session!.sendKeys("Escape");
        await session!.waitForComposer(TIMEOUT);
      }
      const trace = readFileSync(tracePath, "utf8");
      expect(trace.split("event=refusal_fallback ").length - 1).toBe(direct ? 1 : 3);
      expect(trace.split("event=content_filter_resend ").length - 1).toBe(1);
    },
    TIMEOUT * 2,
  );

  test(
    "a provider's refusal ends the turn on its whole message and a working link, naming the model",
    async () => {
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-provider-refusal-",
        [() => fakeGatewaySse([
          { type: "error", error: { code: "cyber_policy", message: CYBER_POLICY_REFUSAL, statusCode: 400 } },
          { type: "finish", finishReason: { unified: "error", raw: "error" } },
        ])],
      );

      await session!.sendText("Review this code.");
      // The prompt comes back to the composer, so the screen is not empty.
      await session!.waitForPane((pane) => pane.includes("retrying.") && turnSettled(pane), TIMEOUT);
      const scrollback = await session!.captureFullScrollback();
      const escapes = await session!.captureFullScrollbackEscapes();

      expect(queuedGateway.requests).toHaveLength(1);
      // The refusal is the turn's last line: it names the model, and no
      // "Request failed" line of fx's own repeats it.
      expect(scrollback).toContain(`✗ The provider refused the request to ${MODEL}.`);
      expect(scrollback.replace(/\s+/g, " ")).toContain("└ cyber_policy: This content was flagged for possible cybersecurity risk.");
      expect(scrollback).toContain("retrying.");
      expect(scrollback).not.toContain("Request failed");
      expect(scrollback).not.toContain("...");
      // The link opens the provider's whole address.
      expect(escapes).toContain(`\x1b]8;;${CYBER_POLICY_LINK}\x1b\\`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "a rejected request waits for the user and Enter sends it again",
    async () => {
      const finalText = "REJECTED_THEN_ANSWERED";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-rejected-",
        [
          () => new Response(
            JSON.stringify({ error: { message: "unsupported parameter" } }),
            { status: 400, headers: { "content-type": "application/json" } },
          ),
          () => fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Send a request the provider rejects once.");
      await session!.waitForText("The provider rejected this request · press esc", TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(1);
      await session!.sendKeys("Enter");
      const scrollback = await waitForScrollback(
        session!,
        (value) => value.includes(finalText),
        "answer after Enter",
      );

      expect(queuedGateway.requests).toHaveLength(2);
      // The provider's reason showed once, while fx waited.
      expect(countOccurrences(scrollback, "unsupported parameter")).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      // The user sent it again, so Ctrl+O keeps the failure as an error, live
      // and after a resume, and names no retry of fx's own.
      const failureRow = /^  Error · \d\d:\d\d:\d\d · invalid request$/;
      const expectFinalFailure = async (who: TmuxSession) => {
        await who.resizeWindow(110, 40);
        await who.sendKeys("C-o");
        const full = await who.waitForPane(
          (pane) => pane.includes("recovered on try 2") && pane.split("\n").some((row) => failureRow.test(row.trimEnd())),
          TIMEOUT,
        );
        const rows = full.split("\n").map((row) => row.trimEnd());
        expect(rows.filter((row) => failureRow.test(row))).toHaveLength(1);
        expect(full).not.toContain("retrying (try");
        await who.sendKeys("C-o");
        await who.waitForComposer(TIMEOUT);
      };
      await session!.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      await expectFinalFailure(session!);
      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: join(root!, "workspace"),
        width: 110,
        height: 40,
        stderrPath: join(root!, "resumed-stderr.log"),
        env: {
          HOME: join(root!, "home"),
          AI_GATEWAY_API_KEY: "fake-route-recovery-key",
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });
      await session.waitForComposer(TIMEOUT);
      await expectFinalFailure(session);
      expect(readFileSync(join(root!, "resumed-stderr.log"), "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "out of credits shows the picker and retries after credits are added",
    async () => {
      const finalText = "CREDITS_ADDED_ANSWER";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-out-of-credits-",
        [
          () => new Response(
            JSON.stringify({ error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } }),
            { status: 403, headers: { "content-type": "application/json" } },
          ),
          () => fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Answer once credits are back.");
      const pane = await session!.waitForAllText(["I added credits, retry", "Switch to another model", "Cancel this turn"], TIMEOUT);
      expect(pane).toContain("Switch to another model");
      expect(pane).toContain("Cancel this turn");
      await session!.sendKeys("Enter");
      const scrollback = await waitForScrollback(
        session!,
        (value) => value.includes(finalText),
        "answer after credits",
      );

      expect(queuedGateway.requests).toHaveLength(2);
      // The provider's reason showed once, while the picker was up.
      expect(countOccurrences(scrollback.replace(/\s+/g, " "), "Buy credits to use AI Gateway.")).toBe(1);
      // The HTTP code row shows only in Ctrl+O, not in the compact scrollback.
      expect(scrollback).not.toContain("credit_card_required");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "interrupted response recovers autonomously without a second user turn",
    async () => {
      const originalPrompt = "Preserve this interactive prompt.";
      const finalText = "Interactive recovery completed.";
      const continued: HoldState = { started: false, cancelled: false };
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-continue-",
        [
          ...Array.from({ length: 10 }, () => retryAfterUnavailable(1)),
          () => heldGatewayResponse(continued, [], [
            { type: "text-delta", id: "answer_1", delta: finalText },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]),
        ],
      );

      await session!.sendText(originalPrompt);
      // Each 503 waits its one-second Retry-After, and the eleventh request
      // starts on its own; there is no pause and no /continue.
      await waitForCondition(() => continued.started, "autonomous continued response");
      expect(queuedGateway.requests).toHaveLength(11);

      // The resend keeps its retry status while the held response stays
      // silent, and the thinking row never takes the line. The bullet
      // blinks, so match the text alone.
      const retryRow = /(?:Connecting|Sending|Waiting for reply) \((?:\d+m )?\d+s\) · try 11/;
      await session!.waitForText(retryRow, TIMEOUT);
      const silentPane = await session!.capturePane();
      expect(silentPane).toMatch(retryRow);
      expect(silentPane).not.toContain("Thinking");
      continued.release?.();
      try {
        await session!.waitForText(finalText, TIMEOUT);
      } catch (err) {
        const stderr = readFileSync(stderrPath, "utf8");
        const scrollback = await session!.captureFullScrollback();
        throw new Error(
          `${String(err)}\n` +
            `session_alive=${session!.isAlive()} request_count=${queuedGateway.requests.length}\n` +
            `stderr:\n${stderr}\nscrollback:\n${scrollback}`,
        );
      }
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(11);
      expect(queuedGateway.requests[10]!.body).toContain(originalPrompt);
      expect(scrollback.split(originalPrompt).length - 1).toBe(1);
      expect(scrollback).toContain(finalText);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "slash continue is an unknown command that cannot disturb an active request",
    async () => {
      const hold: HoldState = { started: false, cancelled: false };
      const finalText = "Active checkpointed request completed once.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-active-continue-",
        [
          () => heldGatewayResponse(hold, [], [
            { type: "text-delta", id: "answer_1", delta: finalText },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
            },
          ]),
        ],
      );

      await session!.sendText("Hold one response while recovery state exists.");
      await waitForCondition(() => hold.started, "held checkpointed request");
      expect(queuedGateway.requests).toHaveLength(1);

      await session!.sendText("/continue");
      const unknown = await waitForScrollback(
        session!,
        (value) => value.includes("Unknown command"),
        "slash continue unknown-command notice",
      );
      expect(unknown).toContain("Unknown command. Try /help.");
      expect(queuedGateway.requests).toHaveLength(1);

      hold.release?.();
      await session!.waitForText(finalText, TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(1);
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  for (const outcome of ["finish", "cancel"] as const) {
    test(
      `reopened recovery shows progress before response text and can ${outcome}`,
      async () => {
        const interrupted: HoldState = { started: false, cancelled: false };
        const resumed: HoldState = { started: false, cancelled: false };
        const prompt = "Read before.txt, then report the result.";
        const finalText = "Reopened recovery completed once.";
        const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
          "fx-tui-recovery-progress-",
          [
            fakeGatewayToolCall("read_before_resume", "read_file", { path: "before.txt" }),
            () => heldGatewayResponse(interrupted),
            () => heldGatewayResponse(resumed, [], [
              { type: "text-delta", id: "answer_1", delta: finalText },
              { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
            ]),
          ],
        );
        writeFileSync(join(root!, "workspace", "before.txt"), "Completed read survives restart.\n");
        await session!.sendText(prompt);
        await waitForCondition(() => interrupted.started, "checkpointed response");
        await session!.kill();
        session = null;
        const resumedStderr = join(root!, "resumed-stderr.log");
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume last`,
          cwd: join(root!, "workspace"),
          width: 100,
          height: 32,
          stderrPath: resumedStderr,
          env: {
            HOME: join(root!, "home"),
            AI_GATEWAY_API_KEY: "fake-route-recovery-key",
            FX_AUTO_UPGRADE: "0",
            FX_PERMISSION_MODE: "auto",
            FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
            FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
            FX_MODEL: MODEL,
          },
        });
        await session.waitForComposer(TIMEOUT);
        // The closed window left the turn open. Reopening sends the request
        // again on its own (`tests/tla/recovery/Resume.tla` AutoResumes).
        await waitForCondition(() => resumed.started, "admitted resumed response");
        await session.waitForText("Resuming the interrupted request", TIMEOUT);
        // The status row says which attempt is resuming the request, and it
        // keeps saying so while the resumed response is silent.
        await session.waitForText("Resuming the interrupted request (try", TIMEOUT);
        const silentPane = await session.capturePane();
        expect(silentPane).toContain("Resuming the interrupted request (try");
        expect(silentPane).not.toContain("Thinking");
        expect(queuedGateway.requests).toHaveLength(3);

        if (outcome === "finish") {
          resumed.release?.();
          await session.waitForText(finalText, TIMEOUT);
        } else {
          await session.sendInterruptEscapePair(TIMEOUT);
          await session.waitForText("What can fx do differently?", TIMEOUT);
        }
        await session.waitForPane((pane) => !pane.includes("Resuming the interrupted request (try") && hasEmptyComposer(pane), TIMEOUT);
        const scrollback = await session.captureFullScrollback();
        // The prompt shows once in the history; the resume line above it
        // names the session by the same text.
        expect(scrollback.split(`┃ ${prompt}`).length - 1).toBe(1);
        expect(scrollback.split("● Read before.txt").length - 1).toBe(1);
        expect(scrollback.split(finalText).length - 1).toBe(outcome === "finish" ? 1 : 0);
        expect(queuedGateway.requests).toHaveLength(3);
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(readFileSync(resumedStderr, "utf8")).toBe("");
      },
      TIMEOUT * 2,
    );
  }

  // fx often sees a closed window as its terminal hanging up before SIGHUP
  // reaches it. This fx starts with SIGHUP blocked, so the hang-up is all it
  // sees, and the window must still close as SIGHUP closes it.
  test.skipIf(!Bun.which("python3"))(
    "a window that hangs up before SIGHUP reaches fx resumes its request on reopen",
    async () => {
      const interrupted: HoldState = { started: false, cancelled: false };
      const resumed: HoldState = { started: false, cancelled: false };
      const prompt = "Read before.txt, then report the result.";
      const finalText = "Hung-up window recovered once.";
      const blockSighup =
        `python3 -c 'import os, signal, sys; signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); os.execvp(sys.argv[1], sys.argv[1:])'`;
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-hangup-",
        [
          fakeGatewayToolCall("read_before_hangup", "read_file", { path: "before.txt" }),
          () => heldGatewayResponse(interrupted),
          () => heldGatewayResponse(resumed, [], [
            { type: "text-delta", id: "answer_1", delta: finalText },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]),
        ],
        { cmd: `${blockSighup} ${shellQuote(FX_BIN)}` },
      );
      writeFileSync(join(root!, "workspace", "before.txt"), "Completed read survives the hang-up.\n");
      await session!.sendText(prompt);
      await waitForCondition(() => interrupted.started, "checkpointed response");
      const firstPid = session!.processPid();
      await session!.kill();
      session = null;
      await waitForCondition(() => !isProcessAlive(firstPid), "fx to exit after its window closed");

      const resumedStderr = join(root!, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: join(root!, "workspace"),
        width: 100,
        height: 32,
        stderrPath: resumedStderr,
        env: {
          HOME: join(root!, "home"),
          AI_GATEWAY_API_KEY: "fake-route-recovery-key",
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: MODEL,
        },
      });
      await session.waitForComposer(TIMEOUT);
      // The hang-up left the turn open, so reopening sends the request again
      // on its own (`tests/tla/recovery/Resume.tla` Close and AutoResumes).
      await waitForCondition(() => resumed.started, "resumed request after the hang-up");
      await session.waitForText("Resuming the interrupted request", TIMEOUT);
      resumed.release?.();
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForPane((pane) => hasEmptyComposer(pane), TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      expect(scrollback).not.toContain("Cancelled");
      expect(scrollback.split(`┃ ${prompt}`).length - 1).toBe(1);
      expect(scrollback.split("● Read before.txt").length - 1).toBe(1);
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(queuedGateway.requests).toHaveLength(3);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  // A window can also close while fx is blocked writing a frame, as when
  // tmux falls behind reading the pane on a busy machine. The write fails
  // before fx sees the hang-up on its input, and fx must still close as a
  // hang-up. This test's own tmux server stops reading the pane until fx
  // blocks in a write, then goes away under that write. SIGHUP stays
  // blocked, so the failed write is all fx sees.
  test.skipIf(!Bun.which("python3"))(
    "a window that closes while fx is blocked writing a frame resumes its request on reopen",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-recovery-blocked-write-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const statusPath = join(root, "exit-status");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const prompt = "Stream until the window closes.";
      const finalText = "Blocked write recovered once.";
      const resumed: HoldState = { started: false, cancelled: false };
      let streaming: ReturnType<typeof setInterval> | undefined;
      const queuedGateway = startFakeGateway([
        // Paragraphs keep coming, so fx keeps writing frames.
        () => new Response(new ReadableStream<Uint8Array>({
          start(controller) {
            const encoder = new TextEncoder();
            let n = 0;
            streaming = setInterval(() => {
              try {
                controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: `word${n++} ${"x".repeat(60)}\n\n` })}\n\n`));
              } catch {
                clearInterval(streaming);
              }
            }, 2);
          },
          cancel() {
            clearInterval(streaming);
          },
        }), { headers: { "content-type": "text/event-stream" } }),
        () => heldGatewayResponse(resumed, [], [
          { type: "text-delta", id: "answer_1", delta: finalText },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]),
      ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      gateway = queuedGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-route-recovery-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      };
      // The wrapper blocks SIGHUP for itself and fx, and records fx's exit status.
      const wrapper =
        `python3 -c 'import signal, subprocess, sys; signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); status = subprocess.run(sys.argv[2:]).returncode; open(sys.argv[1], "w").write(str(status))'`;
      const socketName = `fx-e2e-blocked-write-${process.pid}-${Date.now()}`;
      session = await TmuxSession.create({
        cmd: `${wrapper} ${statusPath} ${shellQuote(FX_BIN)}`,
        cwd: workspace,
        width: 72,
        height: 24,
        stderrPath,
        socketName,
        env: { ...env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "frame_commit" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText(prompt);
      await session.waitForPane((pane) => /word\d+/.test(pane), TIMEOUT);

      const serverFormat = (format: string) =>
        tmux(["display-message", "-p", format], { encoding: "utf8", server: socketName }).trim();
      const serverPid = Number(serverFormat("#{pid}"));
      const socketPath = serverFormat("#{socket_path}");
      try {
        // tmux stops reading the pane. Once the pty is full, a frame write
        // blocks, and fx's trace of committed frames stops growing while
        // the answer still streams.
        process.kill(serverPid, "SIGSTOP");
        let size = -1;
        let quietPolls = 0;
        await waitForCondition(() => {
          const now = readFileSync(tracePath).length;
          quietPolls = now === size ? quietPolls + 1 : 0;
          size = now;
          return quietPolls >= 20;
        }, "fx to block in a frame write");
      } finally {
        // The window goes away under that write.
        process.kill(serverPid, "SIGKILL");
        session = null;
        rmSync(socketPath, { force: true });
      }
      await waitForCondition(
        () => existsSync(statusPath) && readFileSync(statusPath, "utf8") !== "",
        "fx to exit after its window closed",
      );
      clearInterval(streaming);

      // fx closed as a hang-up: it printed nothing and ended with SIGHUP's
      // status, and the frame the hang-up broke is in its trace.
      const frameFailures = readFileSync(tracePath, "utf8").split("\n").filter((line) => line.includes("cleanup=failed"));
      expect({
        stderr: readFileSync(stderrPath, "utf8"),
        status: readFileSync(statusPath, "utf8"),
        frameFailures,
      }).toEqual({ stderr: "", status: "129", frameFailures: [expect.stringContaining("err=TerminalHungUp")] });

      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        width: 100,
        height: 32,
        stderrPath: resumedStderr,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      // The close saved the request, so reopening sends it again on its own
      // (`tests/tla/recovery/Resume.tla` Close and AutoResumes).
      await waitForCondition(() => resumed.started, "resumed request after the window closed");
      await session.waitForText("Resuming the interrupted request", TIMEOUT);
      resumed.release?.();
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForPane((pane) => hasEmptyComposer(pane), TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      expect(scrollback).not.toContain("Cancelled");
      expect(scrollback.split(`┃ ${prompt}`).length - 1).toBe(1);
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(queuedGateway.requests).toHaveLength(2);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  // fx queries cursor position (`\x1b[6n`) immediately before enabling
  // interactive terminal modes via `writeLifecycleTerminalBytes`. Closing the
  // pty master upon seeing `\x1b[6n` hits startup mode writes deterministically.
  test.skipIf(!Bun.which("python3"))(
    "a window that closes during startup exits quietly without a disk error or crash report",
    () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-startup-hangup-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const driver = [
        "import fcntl, os, pty, select, struct, subprocess, sys, termios",
        "fx_bin, cwd, stderr_path = sys.argv[1:4]",
        "master, slave = pty.openpty()",
        "fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 32, 100, 0, 0))",
        "def preexec():",
        "    os.dup2(slave, 0)",
        "    os.dup2(slave, 1)",
        "    err_fd = os.open(stderr_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
        "    os.dup2(err_fd, 2)",
        "    if err_fd > 2: os.close(err_fd)",
        "    if slave > 2: os.close(slave)",
        "    os.close(master)",
        "proc = subprocess.Popen([fx_bin], cwd=cwd, preexec_fn=preexec, close_fds=False)",
        "os.close(slave)",
        "buf = bytearray()",
        "while True:",
        "    ready, _, _ = select.select([master], [], [], 10.0)",
        "    if not ready:",
        "        proc.kill()",
        "        proc.wait(timeout=4)",
        "        raise TimeoutError('timed out waiting for cursor probe')",
        "    buf.extend(os.read(master, 4096))",
        "    if b'\\x1b[6n' in buf:",
        "        os.close(master)",
        "        break",
        "print(proc.wait(timeout=10))",
      ].join("\n");

      const env: Record<string, string> = {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        HOME: home,
        TERM: "xterm-256color",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_THEME: "dark",
      };
      const result = execFileSync("python3", ["-c", driver, FX_BIN, workspace, stderrPath], {
        env,
        encoding: "utf8",
      }).trim();

      expect({
        status: result,
        stderr: readFileSync(stderrPath, "utf8"),
        crashReport: existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl")),
      }).toEqual({ status: "0", stderr: "", crashReport: false });
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable() || !Bun.which("python3"))(
    "a window that closes during an idle session exits quietly without a disk error or crash report",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-idle-hangup-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const statusPath = join(root, "exit-status");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const wrapper =
        `python3 -c 'import signal, subprocess, sys; signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); status = subprocess.run(sys.argv[2:]).returncode; open(sys.argv[1], "w").write(str(status))'`;
      session = await TmuxSession.create({
        cmd: `${wrapper} ${statusPath} ${shellQuote(FX_BIN)}`,
        cwd: workspace,
        width: 100,
        height: 32,
        stderrPath,
        env: {
          HOME: home,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
        },
      });
      await session.waitForComposer(TIMEOUT);
      const pid = session.processPid();
      await session.kill();
      session = null;

      await waitForCondition(
        () => existsSync(statusPath) && readFileSync(statusPath, "utf8") !== "" && !isProcessAlive(pid),
        "fx to exit after its idle window closed",
      );

      expect({
        status: readFileSync(statusPath, "utf8").trim(),
        stderr: readFileSync(stderrPath, "utf8"),
        crashReport: existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl")),
      }).toEqual({ status: "0", stderr: "", crashReport: false });
    },
    TIMEOUT,
  );

  test(
    "recovering tool lifecycle admits resumed tools on the same turn",
    async () => {
      const finalText = "Resumed tool lifecycle completed.";
      const secondRead = createHeldSseStream();
      secondRead.sendRaw(sseData({
        type: "tool-call",
        toolCallId: "read_after_pause",
        toolName: "read_file",
        input: { path: "after.txt" },
      }));
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-tool-lifecycle-",
        [
          fakeGatewayToolCall("read_before_pause", "read_file", { path: "before.txt" }),
          ...Array.from({ length: 10 }, () => retryAfterUnavailable(1)),
          secondRead.response,
          fakeGatewayFinalText(finalText),
        ],
      );
      writeFileSync(join(root!, "workspace", "before.txt"), "before\n");
      writeFileSync(join(root!, "workspace", "after.txt"), "after\n");

      await session!.sendText("Read both fixture files across recovery.");
      try {
        await session!.waitForText("Preparing to read after.txt · 1 completed", TIMEOUT);
        expect(queuedGateway.requests).toHaveLength(12);
        secondRead.sendRaw(sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }) + sseData("[DONE]"));
      } finally {
        secondRead.close();
      }
      await session!.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(13);
      expect(scrollback).toContain("● Read before.txt, after.txt");
      expect(scrollback).not.toContain("Preparing to read");
      expect(scrollback).not.toContain("Pending read");
      expect(scrollback).toContain(finalText);
      await session!.sendKeys("C-o");
      await session!.waitForAllText(["esc close · pgup/pgdn scroll", "● Read after.txt", "recovered on try 11"], TIMEOUT);
      await session!.sendKeys("PageUp");
      await session!.waitForAllText(["esc close · pgup/pgdn scroll", "● Read before.txt", "retrying (try 2)"], TIMEOUT);
      await session!.sendKeys("C-o");
      await session!.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "Fast failure recovery preserves exact model identity through autonomous retries",
    async () => {
      const finalText = "Fast identity recovery completed.";
      const responses: FakeGatewayResponse[] = [];
      for (let index = 0; index < 10; index += 1) {
        responses.push(retryAfterUnavailable(1));
      }
      responses.push(fakeGatewayFinalText(finalText));
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-fast-budget-",
        responses,
        {
          model: GLM_MODEL,
          models: [{
            id: GLM_MODEL,
            type: "language",
            tags: ["tool-use"],
            fast_options: [{ type: "toggle" }],
          }],
          settings: { model: GLM_MODEL, fast_mode: true },
        },
      );

      await session!.sendText("Preserve the Fast recovery budget.");
      // Retries never stop on a budget: the eleventh request runs on its own
      // and recovers.
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);

      expect(queuedGateway.requests).toHaveLength(11);
      for (const request of queuedGateway.requests) {
        expect(request.headers.get("ai-language-model-id")).toBe(GLM_MODEL);
      }
      // Fast holds through two gateway errors; after the third in a row the
      // rest of the request goes out at standard speed.
      for (const request of queuedGateway.requests.slice(0, 3)) {
        const fastRequest = JSON.parse(request.body);
        expect(fastRequest).not.toHaveProperty("fast");
        expect(fastRequest).toMatchObject({
          providerOptions: { gateway: { speed: "fast" } },
        });
      }
      for (const request of queuedGateway.requests.slice(3)) {
        const retryRequest = JSON.parse(request.body);
        expect(retryRequest).not.toHaveProperty("fast");
        expect(retryRequest.providerOptions?.gateway).toEqual({ caching: "auto" });
      }
      const scrollback = await session!.captureFullScrollback();
      expect(scrollback).toContain(finalText);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "process restart during backoff preserves a direct Fast model ID",
    async () => {
      const directFastModel = `${GLM_MODEL}-fast`;
      const finalText = "Canonical route recovered after process restart.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-fast-backoff-restart-",
        [retryAfterUnavailable(5), fakeGatewayFinalText(finalText)],
        {
          model: directFastModel,
          models: [
            { id: directFastModel, type: "language", tags: ["tool-use"] },
            { id: GLM_MODEL, type: "language", tags: ["tool-use"] },
          ],
          settings: { model: directFastModel, fast_mode: false },
        },
      );

      await session!.sendText("Keep the canonical fallback through restart.");
      await session!.waitForText(
        "⚠ Gateway error · in",
        TIMEOUT,
      );
      expect(queuedGateway.requests).toHaveLength(1);
      expect(queuedGateway.requests[0]!.headers.get("ai-language-model-id")).toBe(
        directFastModel,
      );

      await session!.kill();
      session = null;
      const resumedStderrPath = join(root!, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: join(root!, "workspace"),
        width: 72,
        height: 24,
        minimumHistoryLines: 200,
        stderrPath: resumedStderrPath,
        env: {
          HOME: join(root!, "home"),
          AI_GATEWAY_API_KEY: "fake-route-recovery-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: directFastModel,
        },
      });
      await session.waitForComposer(TIMEOUT);
      // A window closed during the wait resends at once on reopening: the
      // downtime served as the wait (`tests/tla/recovery/Resume.tla`
      // AutoResumes).
      await session.waitForText(finalText, TIMEOUT);

      expect(queuedGateway.requests).toHaveLength(2);
      expect(queuedGateway.requests[1]!.headers.get("ai-language-model-id")).toBe(
        directFastModel,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "Escape during provider recovery backoff cancels without ModelError",
    async () => {
      // The middle failure carries partial output, so the next resend
      // restarts that response; the Escape pair then lands inside the third
      // failure's backoff, the longest of the three.
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-backoff-cancel-",
        [
          providerErrorResponse("route failed once"),
          fakeGatewaySse([
            { type: "text-delta", id: "answer_1", delta: "partial recovery output" },
            {
              type: "error",
              error: { code: "provider_error", message: "route failed twice" },
            },
            {
              type: "finish",
              finishReason: { unified: "error", raw: "provider_error" },
              usage: {
                inputTokens: { total: 1 },
                outputTokens: { total: 1 },
              },
            },
          ]),
          providerErrorResponse("route failed three times"),
          fakeGatewayFinalText("must not send"),
        ],
      );

      await session!.sendText("Cancel during provider recovery backoff.");
      await session!.waitForText(
        /⚠ Gateway error · in \ds \(try 4\)/,
        TIMEOUT,
      );
      await session!.sendKeys("Escape");
      await session!.waitForText("▪ Cancelled", TIMEOUT);
      await session!.waitForComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(3);
      // The cancel stopped a wait for the gateway, not fx's work.
      expect(scrollback).not.toContain("What can fx do differently?");
      expect(scrollback).not.toContain("⊘ Cancelled");
      expect(scrollback).not.toContain("Cancelling");
      expect(scrollback).not.toContain("Request failed: ModelError");
      expect(scrollback).not.toContain("must not send");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a restarted answer replaces the half answer it broke off",
    async () => {
      const partialText = "Partial output before EOF.";
      const finalText = "Recovered final output once.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-partial-continue-",
        [
          partialEofResponse(partialText),
          ...Array.from({ length: 9 }, () => retryAfterUnavailable(1)),
          fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Recover the interrupted response without duplication.");
      // The interrupted stream and the nine 503s recover without a pause; the
      // eleventh request is the automatic continuation.
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(11);
      // The new answer took the half answer's place, in scrollback too.
      expect(scrollback).not.toContain(partialText);
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(scrollback).not.toContain("Restarted the answer");
      expect(scrollback).not.toContain("Response interrupted");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a restarted answer replaces a several-line half answer still on screen",
    async () => {
      const partialLines = Array.from({ length: 6 }, (_, index) => `On-screen half line ${index + 1}.`);
      const finalText = "Recovered final output after a several-line half answer.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-medium-partial-",
        [
          partialEofResponse(partialLines.join("\n\n")),
          fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Write a few lines that break off.");
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(2);
      expect(scrollback).not.toContain("On-screen half line");
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(scrollback).not.toContain("Restarted the answer");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a half answer that scrolled into history stays and a short line marks the restart",
    async () => {
      const partialLines = Array.from({ length: 80 }, (_, index) => `Half answer line ${index + 1}.`);
      const finalText = "Recovered final output after a tall half answer.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-tall-partial-",
        [
          partialEofResponse(partialLines.join("\n\n")),
          fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Write a long answer that breaks off.");
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(2);
      // Rows past the screen top are in the terminal's history, which fx
      // cannot change, so the half answer stays, once, and a line marks the
      // restart before the new answer.
      expect(scrollback.split("Half answer line 1.").length - 1).toBe(1);
      expect(scrollback.split("Half answer line 80.").length - 1).toBe(1);
      expect(scrollback.split("↻ Restarted the answer").length - 1).toBe(1);
      expect(scrollback.indexOf("Half answer line 80.")).toBeLessThan(scrollback.indexOf("↻ Restarted the answer"));
      expect(scrollback.indexOf("↻ Restarted the answer")).toBeLessThan(scrollback.indexOf(finalText));
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a half answer with a finished code block stays and a short line marks the restart",
    async () => {
      const partialText = "Intro before the code.\n\n```js\nconst kept = 1;\n```\n\nText after the code";
      const finalText = "Recovered final output after code.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-code-partial-",
        [
          partialEofResponse(partialText),
          fakeGatewayFinalText(finalText),
        ],
      );

      await session!.sendText("Write an answer with code that breaks off.");
      await session!.waitForText(finalText, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests).toHaveLength(2);
      // The finished code block is final, so the half answer stays.
      expect(scrollback.split("const kept = 1;").length - 1).toBe(1);
      expect(scrollback.split("↻ Restarted the answer").length - 1).toBe(1);
      expect(scrollback.indexOf("↻ Restarted the answer")).toBeLessThan(scrollback.indexOf(finalText));
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a terminal failure after a retry restores the prompt",
    async () => {
      const prompt = "Recover the stalled response.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-terminal-restore-",
        [
          () => new Response("", { headers: { "content-type": "text/event-stream" } }),
          () => tooDeepEventResponse(),
        ],
      );

      await session!.sendText(prompt);
      // The dropped stream waits and resends; the resend then fails in a way
      // no retry can fix, so the turn stops and hands the prompt back.
      const scrollback = await waitForScrollback(
        session!,
        (value) => /stopped after 2\s+attempts/.test(value),
        "terminal failure after a retry",
      );
      expect(scrollback).toContain("unreadable reply");
      expect(scrollback).not.toContain("InvalidGatewaySseEvent");
      expect(queuedGateway.requests).toHaveLength(2);
      const restored = await session!.waitForPane(
        (pane) => lastComposerLine(pane) === `┃ ${prompt}`,
        TIMEOUT,
      );
      expect(lastComposerLine(restored)).toBe(`┃ ${prompt}`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a terminal failure after a retry keeps a draft typed during the retry window, and the prompt follows it",
    async () => {
      const prompt = "Recover the stalled response while I type.";
      const draft = "my unsent draft from the retry window";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-recovery-terminal-keeps-draft-",
        [
          () => new Response("", { headers: { "content-type": "text/event-stream" } }),
          () => tooDeepEventResponse(),
        ],
      );

      await session!.sendText(prompt);
      // Occupy the composer while the turn waits to retry; the prompt fx
      // gives back after the terminal failure must never clobber the draft,
      // and must not be lost either: it follows the draft.
      await session!.sendLiteral(draft);
      await waitForScrollback(
        session!,
        (value) => /stopped after 2\s+attempts/.test(value),
        "terminal failure after a retry",
      );
      expect(queuedGateway.requests).toHaveLength(2);
      // The transcript echo also starts with the composer glyph, so only the
      // last composer rows are the live input buffer.
      const pane = await session!.waitForPane((value) => lastComposerLine(value)?.includes(prompt) ?? false, TIMEOUT);
      const rows = pane.split("\n").filter(isComposerLine);
      expect(rows.findLastIndex((row) => row.includes(draft))).toBeGreaterThan(-1);
      expect(rows.findLastIndex((row) => row.includes(draft))).toBeLessThan(rows.findLastIndex((row) => row.includes(prompt)));
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  const stallPartial = 'data: {"type":"text-delta","id":"answer_1","delta":"I will trim the rest next."}\n\n';
  // Each failed response ends without a finish event.
  const stallShapes = {
    "after partial text": () => () =>
      new Response(stallPartial, { headers: { "content-type": "text/event-stream" } }),
    "before any text": () => () =>
      new Response("", { headers: { "content-type": "text/event-stream" } }),
  } as const;

  for (const [shape, stalledResponse] of Object.entries(stallShapes)) {
    test(
      `repeated stream failures after tool work keep retrying and keep the work for the next prompt and after resume (${shape})`,
      async () => {
        const marker = "STALL_WORK_E2E_PROMPT";
        const prompt = `Trim the demo to the voice parts. ${marker}`;
        const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
          "fx-tui-recovery-stall-keeps-work-",
          [
            fakeGatewayToolCall("stall_work_write", "write_file", {
              path: "stall-proof.txt",
              content: "STALL_WORK_FILE_SENTINEL\n",
            }),
            ...Array.from({ length: 3 }, stalledResponse),
            () => fakeGatewayFinalText("CONTINUE_AFTER_STALL_OK"),
            () => fakeGatewayFinalText("AFTER_RESUME_OK"),
          ],
        );

        await session!.sendText(prompt);
        // fx never stops on repeated failures: it keeps resending until the
        // answer arrives, with no "continue" from the user.
        await session!.waitForText("CONTINUE_AFTER_STALL_OK", TIMEOUT * 2);
        await session!.waitForStableComposer(TIMEOUT);
        expect(queuedGateway.requests).toHaveLength(5);
        // The tool ran once, before the failures; its change is on disk.
        expect(readFileSync(join(root!, "workspace", "stall-proof.txt"), "utf8")).toBe(
          "STALL_WORK_FILE_SENTINEL\n",
        );
        // The request that finally answered still carries the prompt once and
        // the completed tool call, and the turn never ended early.
        const continued = queuedGateway.requests[4]!.body;
        expect(continued.split(marker).length - 1).toBe(1);
        expect(continued).toContain("stall_work_write");
        expect(continued).not.toContain("<turn_aborted>");
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
        const resumedStderr = join(root!, "resumed-stderr.log");
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume last`,
          cwd: join(root!, "workspace"),
          width: 72,
          height: 24,
          stderrPath: resumedStderr,
          env: {
            HOME: join(root!, "home"),
            AI_GATEWAY_API_KEY: "fake-route-recovery-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_PERMISSION_MODE: "auto",
            FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
            FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
            FX_MODEL: MODEL,
          },
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("What did you change before the connection failed?");
        await session.waitForText("AFTER_RESUME_OK", TIMEOUT);
        await session.waitForStableComposer(TIMEOUT);
        expect(queuedGateway.requests).toHaveLength(6);
        // The resumed conversation holds the finished turn exactly once.
        const resumed = queuedGateway.requests[5]!.body;
        expect(resumed.split(marker).length - 1).toBe(1);
        expect(resumed).toContain("stall_work_write");
        expect(resumed).not.toContain("<turn_aborted>");
        expect(resumed).toContain("CONTINUE_AFTER_STALL_OK");
        expect(readFileSync(resumedStderr, "utf8")).toBe("");
      },
      TIMEOUT * 3,
    );
  }

  test(
    "Fast route failure automatically falls back without changing transcript history",
    async () => {
      const finalText = "Recovered after disabling Fast.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-disable-fast-",
        [
          // Fast holds through two gateway errors; the third in a row makes
          // the next resend go out without it.
          providerErrorResponse("fast route failed once"),
          providerErrorResponse("fast route failed twice"),
          providerErrorResponse("fast route failed three times"),
          fakeGatewayFinalText(finalText),
        ],
        {
          model: GLM_MODEL,
          models: [{
            id: GLM_MODEL,
            type: "language",
            tags: ["tool-use"],
            fast_options: [{ type: "toggle" }],
          }],
          settings: {
            model: GLM_MODEL,
            fast_mode: true,
            permission_mode: "auto",
          },
        },
      );

      await session!.sendText("Recover by disabling Fast.");
      await session!.waitForText(finalText, TIMEOUT);
      const scrollback = await waitForScrollback(
        session!,
        (value) =>
          value.includes(finalText) &&
          TURN_SUMMARY_WITH_TOKENS.test(value),
        "Fast recovery final transcript",
      );

      expect(queuedGateway.requests.length).toBe(4);
      for (const request of queuedGateway.requests) {
        expect(request.headers.get("ai-language-model-id")).toBe(GLM_MODEL);
      }
      for (const request of queuedGateway.requests.slice(0, 3)) {
        const fastRequest = JSON.parse(request.body);
        expect(fastRequest).not.toHaveProperty("fast");
        expect(fastRequest).toMatchObject({
          providerOptions: { gateway: { speed: "fast" } },
        });
      }
      const finalRequest = JSON.parse(queuedGateway.requests[3]!.body);
      expect(finalRequest).not.toHaveProperty("fast");
      expect(finalRequest.providerOptions?.gateway).toEqual({ caching: "auto" });
      expect(scrollback).toContain(finalText);
      expect(scrollback).toMatch(TURN_SUMMARY_WITH_TOKENS);
      // The status row never becomes transcript.
      expect(scrollback).not.toContain("Gateway error ·");
      expect(scrollback).not.toContain("What should fx do?");
      expect(scrollback).not.toContain("Request failed: ModelError");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "TUI names the model in turn context, announces /model switches in <fx-context-update>, and keeps frozen instructions identical",
    async () => {
      const modelB = "openai/gpt-5.4";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-model-identity-",
        [
          fakeGatewayFinalText("TUI_MODEL_TURN_1"),
          fakeGatewayFinalText("TUI_MODEL_TURN_2"),
          fakeGatewayFinalText("TUI_MODEL_TURN_3"),
        ],
        {
          models: [
            { id: MODEL, type: "language", tags: ["tool-use"] },
            { id: modelB, type: "language", tags: ["tool-use"] },
          ],
        },
      );

      await session!.sendText("First model turn.");
      await session!.waitForReplyAndTurnEnd("TUI_MODEL_TURN_1", TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);

      await session!.sendText(`/model ${modelB}`);
      await session!.waitForText(`Switched to ${modelB}`, TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);

      await session!.sendText("Second model turn.");
      await session!.waitForReplyAndTurnEnd("TUI_MODEL_TURN_2", TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);

      await session!.sendText("Third model turn.");
      await session!.waitForReplyAndTurnEnd("TUI_MODEL_TURN_3", TIMEOUT);
      await session!.waitForStableComposer(TIMEOUT);

      expect(queuedGateway.requests).toHaveLength(3);
      const parseReq = (body: string) => JSON.parse(body) as { prompt: Array<{ role: string; content: unknown; providerOptions?: unknown }> };
      const leadingSystem = (req: ReturnType<typeof parseReq>) => {
        const firstNonSystem = req.prompt.findIndex((m) => m.role !== "system");
        return req.prompt.slice(0, firstNonSystem < 0 ? req.prompt.length : firstNonSystem);
      };
      const req1 = parseReq(queuedGateway.requests[0]!.body);
      const req2 = parseReq(queuedGateway.requests[1]!.body);
      const req3 = parseReq(queuedGateway.requests[2]!.body);

      const sys1 = leadingSystem(req1);
      const sys2 = leadingSystem(req2);
      const sys3 = leadingSystem(req3);
      expect(JSON.stringify(sys2)).toBe(JSON.stringify(sys1));
      expect(JSON.stringify(sys3)).toBe(JSON.stringify(sys1));

      const turnCtx1 = sys1.map((m) => contentText(m.content)).find((text) => text.includes("<fx-turn-context>")) ?? "";
      expect(turnCtx1).toMatch(new RegExp(`date_utc: \\d{4}-\\d{2}-\\d{2}\\nmodel: ${MODEL}\\n`));

      const latestUser2 = contentText(req2.prompt.filter((m) => m.role === "user").at(-1)?.content);
      expect(latestUser2).toContain("<fx-context-update>");
      expect(latestUser2).toMatch(new RegExp(`date_utc: \\d{4}-\\d{2}-\\d{2}\\nmodel: ${modelB}\\n`));

      const latestUser3 = contentText(req3.prompt.filter((m) => m.role === "user").at(-1)?.content);
      expect(latestUser3).not.toContain("<fx-context-update>");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "provider error after assistant output restarts the response in its place",
    async () => {
      const firstCatalogModel = "anthropic/claude-fable-5";
      const finalText = "A complete replacement response.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-unsafe-text-",
        [providerErrorAfterTextResponse(), fakeGatewayFinalText(finalText)],
        {
          models: [
            {
              id: firstCatalogModel,
              type: "language",
              released: 1,
              tags: ["tool-use"],
            },
            {
              id: MODEL,
              type: "language",
              released: 1,
              tags: ["tool-use"],
            },
          ],
        },
      );

      await session!.sendText("Fail after visible output.");
      await session!.waitForText(finalText, TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests.length).toBe(2);
      // The restarted response took the broken-off one's place.
      expect(scrollback).not.toContain("partial unsafe output");
      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(scrollback).not.toContain("What should fx do?");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "a stream error after a partial line leaves no tail text on screen",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-midline-error-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const finalText = "A complete replacement response.";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-delta", id: "answer_1", delta: "Streaming **bold" },
          { type: "finish", finishReason: { unified: "error", raw: "provider_error" } },
        ]),
        fakeGatewayFinalText(finalText),
      ]);
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 2_000,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-midline-error-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Fail mid line.");
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForPane(turnSettled, TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(scrollback).not.toContain("Streaming");
      expect(scrollback).not.toContain("**");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "Escape on a partial line keeps the shown words once, formatted, before what follows",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-midline-cancel-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      // The bold run is closed, so it shows; the last word can still grow, so it
      // waits, and so do the two before it, which a later word could still move
      // to another row.
      const partial = "Streaming **bold** run and two more";
      const holdState: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      gateway = startFakeGateway([
        () =>
          heldGatewayResponse(holdState, [
            { type: "text-delta", id: "cancelled_partial", delta: partial },
          ]),
        fakeGatewayFinalText("After cancel answer."),
      ]);
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 2_000,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-midline-cancel-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Cancel mid line.");
      await session.waitForText("Streaming bold", TIMEOUT);
      expect(await session.capturePane()).not.toContain("**");
      await session.sendInterruptEscapePair();
      await session.waitForPane(turnSettled, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Next prompt.");
      await session.waitForText("After cancel answer.", TIMEOUT);
      await session.waitForPane(turnSettled, TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const escaped = await session.captureFullScrollbackEscapes();
      const boldSgr = /\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/;
      const streamedRow = escaped.split("\n").find((row) => row.includes("Streaming")) ?? "";
      const sgrBeforeBold =
        streamedRow.slice(0, streamedRow.indexOf("bold")).match(/(?:\x1b\[[0-9;]*m)+$/)?.[0] ?? "";

      expect(scrollback.split("Streaming bold").length - 1).toBe(1);
      expect(scrollback).not.toContain("**");
      expect(sgrBeforeBold).toMatch(boldSgr);
      expect(scrollback.indexOf("Streaming bold")).toBeLessThan(scrollback.indexOf("Next prompt."));
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "provider error after streamed tool start regenerates without a recovery modal",
    async () => {
      const finalText = "Recovered after unstarted tool activity.";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-route-unsafe-tool-",
        [providerErrorAfterToolStartResponse(), fakeGatewayFinalText(finalText)],
      );

      await session!.sendText("Fail after tool start.");
      await session!.waitForText(finalText, TIMEOUT);
      const scrollback = await session!.captureFullScrollback();

      expect(queuedGateway.requests.length).toBe(2);
      expect(scrollback).toContain(finalText);
      expect(scrollback).not.toContain("What should fx do?");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "unavailable read_tool_result renders and persists a failed result",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-read-tool-result-failure-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const tracePath = join(root, "trace.log");
      const expectedFailure =
        "read_tool_result failed for handle unknown-dogfood-handle: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.";
      const finalText = "Read tool result failure lifecycle completed.";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const queuedGateway = startFakeGateway([
        fakeGatewayToolCall(
          "read_result_unknown_1",
          "read_tool_result",
          {
            handle: "unknown-dogfood-handle",
            start_byte: 1,
            byte_count: 64,
          },
        ),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = queuedGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-read-tool-result-failure-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Exercise the unavailable tool-result handle.");
      const pane = await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => queuedGateway.requests.length === 2,
        "tool-result continuation request",
      );

      const loggedSession = () => existsSync(storeRoot(home))
        ? savedSessionIds(home).find((id) => existsSync(join(sessionDir(home, id), "log.jsonl")))
        : undefined;
      await waitForCondition(() => loggedSession() !== undefined, "session log");
      const sessionId = loggedSession();
      if (!sessionId) throw new Error("session log was not found");

      const readSavedSession = () =>
        execFxSync(["session", "--id", sessionId, "--json"], {
          cwd: workspace,
          env: fxChildEnv({ HOME: home }),
          encoding: "utf8",
        });
      await waitForCondition(
        () => readSavedSession().includes('"status":"failure"'),
        "completed persisted tool failure",
      );

      const scrollback = await session.captureFullScrollback();
      const continuation = queuedGateway.requests[1]!.body;
      const savedSession = readSavedSession();

      expect(pane).toContain(finalText);
      expect(scrollback).toContain("Couldn't read more output");
      expect(continuation).toContain(expectedFailure);
      expect(savedSession).toContain('"status":"failure"');
      expect(savedSession).toContain(expectedFailure);
      expect(existsSync(tapePath)).toBe(true);
      expect(existsSync(tracePath)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "typing during a streamed response leaves the native cursor visible",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-streaming-caret-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const draft = "draft while stream is active";
      const stream = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const streamingGateway = startFakeGateway([
        () => heldGatewayResponse(stream),
      ]);
      gateway = streamingGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-tui-streaming-caret-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: streamingGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: streamingGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: streamingGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Start the streamed response.");
      await waitForCondition(() => stream.started, "stream start");
      await session.waitForText("Working", TIMEOUT);
      await session.sendLiteral(draft);
      const pane = await session.waitForAllText([draft, "Working"], TIMEOUT);

      // fx records a write after the terminal takes it, so the tape can still
      // lack the draw the screen shows.
      const written = await writtenBytesHolding(tapePath, "the draft's draw and its cursor", (bytes) =>
        cursorAfterLastDraw(bytes.toString("binary"), draft) !== null, TIMEOUT);
      const cursor = cursorAfterLastDraw(written.toString("binary"), draft);

      expect(pane).toContain("Working");
      expect(cursor).toBe("h");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "the activity row says Working from the first frame after Enter, Thinking once the provider starts to reason, and Generating for the answer",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-working-then-thinking-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const prompt = "Think it through, then answer.";
      const answer = "REASONED_ANSWER_SENTINEL";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const encoder = new TextEncoder();
      let stream: ReadableStreamDefaultController<Uint8Array> | null = null;
      let keepAlive: ReturnType<typeof setInterval> | undefined;
      const send = (event: object) => stream!.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
      const close = () => {
        if (keepAlive) clearInterval(keepAlive);
        stream!.enqueue(encoder.encode("data: [DONE]\n\n"));
        stream!.close();
      };
      const heldGateway = startDynamicFakeGateway(() => new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            stream = controller;
            keepAlive = setInterval(() => controller.enqueue(encoder.encode(": hold-reasoning\n\n")), 50);
          },
          cancel() {
            if (keepAlive) clearInterval(keepAlive);
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      ), { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      gateway = heldGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-working-then-thinking-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: heldGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
        },
      });

      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(prompt);
        await waitForCondition(() => stream !== null, "held reasoning stream");
        // The provider took the request, and its model has done nothing yet. The running turn's own row carries
        // its token counts; the starting wait's row, which can still show just after the request left, has none.
        const working = await session.waitForPane((pane) => /\(\d+s\) \(↑\d+/.test(pane), TIMEOUT);
        expect(working).toMatch(/Working \(\d+s\) \(↑\d+/);
        expect(working).not.toMatch(/Thinking|Generating/);

        // Redacted reasoning: a start with no text.
        send({ type: "reasoning-start", id: "reasoning_1", providerMetadata: { anthropic: { redactedData: "opaque" } } });
        const thinking = await session.waitForText("Thinking", TIMEOUT);
        expect(thinking).not.toMatch(/Working|Generating/);

        send({ type: "reasoning-end", id: "reasoning_1" });
        send({ type: "text-start", id: "answer_1" });
        send({ type: "text-delta", id: "answer_1", delta: `${answer} first half` });
        const generating = await session.waitForText("Generating", TIMEOUT);
        expect(generating).not.toMatch(/Working|Thinking/);

        send({ type: "text-delta", id: "answer_1", delta: " and the rest.\n" });
        send({ type: "text-end", id: "answer_1" });
        send({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 4 }, outputTokens: { total: 6 } },
        });
        close();
        await session.waitForReplyAndTurnEnd(answer, TIMEOUT);
      } finally {
        if (keepAlive) clearInterval(keepAlive);
      }

      // Every frame from Enter until the answer shows names the turn's
      // activity: a bullet with no word never shows, not even in the grace
      // (`tests/tla/activity_row/ActivityRow.tla` NoBareDot).
      const frames = replayTape(tapePath, ["--frames"])
        .split(/^--- frame \d+ .*$/m)
        .map((frame) => frame.split("\n").filter((line) => line.startsWith("|") && line.endsWith("|")).map((line) => line.slice(1, -1).trimEnd()));
      const composer = (rows: string[]) => rows.filter((row) => row.startsWith("┃")).at(-1) ?? "";
      const submitted = frames.findIndex((rows) => rows.some((row) => row.includes(prompt)) && !composer(rows).includes(prompt));
      const answered = frames.findIndex((rows) => rows.some((row) => row.includes(answer)));
      expect(submitted).toBeGreaterThanOrEqual(0);
      expect(answered).toBeGreaterThan(submitted);
      for (const rows of frames) {
        expect(rows.filter((row) => row.trim() === "•")).toEqual([]);
      }
      const turnFrames = frames.slice(submitted, answered).filter((rows) => rows.some((row) => row.includes(prompt)));
      expect(turnFrames.length).toBeGreaterThan(0);
      for (const rows of turnFrames) {
        expect(rows.some((row) => /^[• ] (?:Working|Thinking|Generating)\b/.test(row))).toBe(true);
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "idle submitted prompt stays visible across a first-use context notice",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-idle-submit-order-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const tracePath = join(root, "fx-trace.log");
      const framesRoot = join(root, "replay-frames");
      const submittedPrompt = "IDLE_SUBMIT_ORDER_SENTINEL";
      const newerDraft = "RAPID_SECOND_DRAFT_SENTINEL";
      const hold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(
        join(root, "outside-instructions.md"),
        "# Outside instructions\n",
      );
      symlinkSync("../outside-instructions.md", join(workspacePath, "AGENTS.md"));
      const workspace = realpathSync(workspacePath);

      const heldGateway = startFakeGateway([
        () => heldGatewayResponse(hold),
      ]);
      gateway = heldGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 96,
        height: 28,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-idle-submit-order-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: heldGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input,worker",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral(submittedPrompt);
      const preEnterGrid = await session.capturePaneGrid();
      session.sendKeysImmediate(["Enter"]);
      session.sendLiteralImmediate(newerDraft);
      await waitForCondition(
        () => heldGateway.requests.length === 1 && hold.started,
        "held idle submitted prompt stream",
      );
      await session.waitForText("Working", TIMEOUT);
      await session.waitForPane((pane) => composerContains(pane, newerDraft), TIMEOUT);
      const thinkingGrid = await session.capturePaneGrid();
      const rowContaining = (grid: string[], needle: string) => {
        const row = grid.findIndex((line) => line.includes(needle));
        expect(row).toBeGreaterThanOrEqual(0);
        return row;
      };
      expect(rowContaining(thinkingGrid, submittedPrompt)).toBe(
        rowContaining(preEnterGrid, submittedPrompt),
      );
      expect(composerContains(thinkingGrid.join("\n"), newerDraft)).toBe(true);
      await session.sendKeys("C-c");
      await session.waitForPane((pane) => !composerContains(pane, newerDraft), TIMEOUT);
      expect(hold.cancelled).toBe(false);
      await session.sendKeys("C-c");
      const cancelledPane = await session.waitForText(
        "What can fx do differently?",
        TIMEOUT,
      );

      execFxSync(["replay", tapePath, "--frames-dir", framesRoot], {
        encoding: "utf8",
      });
      await assertFirstPaintAfterEnterShowsSubmittedPrompt(tapePath, submittedPrompt);
      await assertSubmittedPromptRowStaysStableAfterEnter(
        tapePath,
        framesRoot,
        submittedPrompt,
      );
      assertTurnRowFramesShowSubmittedPrompt(framesRoot, submittedPrompt);
      const trace = readFileSync(tracePath, "utf8");
      const frameCommitted = trace.indexOf("event=pending_prompt_frame_committed");
      const promptQueued = trace.indexOf("event=prompt_enqueue");
      const workerBegin = trace.indexOf("event=worker_begin");
      expect(frameCommitted).toBeGreaterThanOrEqual(0);
      expect(promptQueued).toBeGreaterThan(frameCommitted);
      expect(workerBegin).toBeGreaterThan(promptQueued);
      expect(composerContains(cancelledPane, newerDraft)).toBe(false);

      expect(hold.cancelled).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "idle submitted prompt keeps its canonical row after a completed turn",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-idle-submit-multiturn-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const framesRoot = join(root, "replay-frames");
      const seedPrompt = "MULTI_TURN_SEED_PROMPT";
      const seedReply = "MULTI_TURN_SEED_REPLY";
      const submittedPrompt = "MULTI_TURN_ROW_SENTINEL";
      const hold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const queuedGateway = startFakeGateway([
        fakeGatewayFinalText(seedReply),
        () => heldGatewayResponse(hold),
      ]);
      gateway = queuedGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 96,
        height: 28,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-idle-submit-multiturn-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(seedPrompt);
      await waitForScrollback(
        session,
        (value) => value.includes(seedReply) && TURN_SUMMARY_WITH_TOKENS.test(value),
        "completed seed turn before idle submission",
      );
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral(submittedPrompt);
      session.sendKeysImmediate(["Enter"]);
      await waitForCondition(
        () => queuedGateway.requests.length === 2 && hold.started,
        "held multi-turn submitted prompt stream",
      );
      await session.waitForText("Working", TIMEOUT);
      await Bun.sleep(250);
      await session.sendKeys("C-c");
      await session.waitForText("What can fx do differently?", TIMEOUT);

      execFxSync(["replay", tapePath, "--frames-dir", framesRoot], {
        encoding: "utf8",
      });
      await assertFirstPaintAfterEnterShowsSubmittedPrompt(tapePath, submittedPrompt);
      await assertSubmittedPromptRowStaysStableAfterEnter(
        tapePath,
        framesRoot,
        submittedPrompt,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  // A streamed code block shows the first backticks of its closing fence as a
  // code row. When the fence completes, that row goes, and a frame that filled
  // the screen must keep the status line and the composer on their rows.
  test(
    "the status line and composer keep their rows while a long reply streams",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steady-footer-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const framesRoot = join(root, "replay-frames");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const paragraph = (label: string) =>
        `${label} explains why an agent keeps one identity while its host changes, and how its inbox decides who may send it messages.`;
      const codeBlock = "```text\nAgent\n ├── Identity    Who am I?\n └── Host        Where am I running?\n```";
      const table = "| Capability | Effort |\n| --- | --- |\n| Move an agent | Small |";
      const sections = ["STEADY_SECTION_1", "STEADY_SECTION_2", "STEADY_SECTION_3"];
      const reply = [
        ...Array.from({ length: 8 }, (_, index) => paragraph(`Opening paragraph ${index + 1}`)),
        ...sections.flatMap((section) => [section, paragraph(section), codeBlock, table]),
        "STEADY_REPLY_END",
      ].join("\n\n");
      // Cut right after the first two backticks of each closing fence, and again
      // after the fence closes and its newline arrives, so each partial-fence row
      // and its removal render in distinct frames without relying on word pacing.
      const pieces: string[] = [];
      let start = 0;
      let fences = 0;
      for (let at = reply.indexOf("```"); at >= 0; at = reply.indexOf("```", at + 3)) {
        fences += 1;
        if (fences % 2 === 1) continue;
        pieces.push(reply.slice(start, at + 2));
        const afterClose = reply.startsWith("\n\n", at + 3) ? at + 5 : at + 3;
        pieces.push(reply.slice(at + 2, afterClose));
        start = afterClose;
      }
      pieces.push(reply.slice(start));
      const releases: Array<() => void> = [];
      const released = pieces.slice(1).map(() => new Promise<void>((resolve) => releases.push(resolve)));
      const encoder = new TextEncoder();
      const streamingGateway = startDynamicFakeGateway(() => new Response(
        new ReadableStream<Uint8Array>({
          async start(controller) {
            const send = (event: object) =>
              controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
            send({ type: "reasoning-start", id: "steady_reasoning" });
            send({ type: "reasoning-delta", id: "steady_reasoning", delta: "Plan the long answer." });
            send({ type: "reasoning-end", id: "steady_reasoning" });
            for (const [index, piece] of pieces.entries()) {
              if (index > 0) await released[index - 1];
              for (const word of piece.match(/\S*\s*/g) ?? []) {
                if (word) send({ type: "text-delta", id: "answer_1", delta: word });
              }
            }
            send({
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
            });
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            controller.close();
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      ));
      gateway = streamingGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 90,
        height: 26,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-steady-footer-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: streamingGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: streamingGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: streamingGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Explain agent hosts at length.");
      // Hold blocks until closed: pausing at the first two backticks of each
      // closing fence holds the code block off screen with footer progress
      // ("Writing code") and never flashes a partial "``" row.
      const partialFenceShown = (pane: string) =>
        pane.split("\n").some((line) => line.trim() === "``");
      for (let index = 0; index < releases.length; index += 2) {
        const heldPane = await session.waitForPane((pane) => pane.includes("Writing code"), TIMEOUT);
        expect(partialFenceShown(heldPane)).toBe(false);
        releases[index]!();
        await session.waitForPane((pane) => !pane.includes("Writing code"), TIMEOUT);
        releases[index + 1]!();
      }
      await session.waitForReplyAndTurnEnd("STEADY_REPLY_END", TIMEOUT);

      execFxSync(["replay", tapePath, "--frames-dir", framesRoot], { encoding: "utf8" });
      const framesDir = join(framesRoot, "frames");
      const composerRow = (grid: string[]) => grid.findLastIndex((line) => line.startsWith("|┃"));
      const statusRow = (grid: string[]) =>
        grid.findLastIndex((line) => /^\|.{0,2}(?:Generating|Writing (?:code|table))\b/.test(line));
      const frames = readdirSync(framesDir)
        .filter((name) => name.endsWith(".grid.txt"))
        .sort()
        .map((name) => ({ name, grid: readFileSync(join(framesDir, name), "utf8").split("\n") }));
      for (const frame of frames) {
        expect(frame.grid.some((line) => /^\|[\s]*``[\s]*\|$/.test(line))).toBe(false);
      }
      const bottomComposerRow = composerRow(frames.at(-1)!.grid);
      // From the first frame whose composer reached its last row, every frame
      // keeps the composer there, and the status line on one row.
      const filled = frames.findIndex((frame) => composerRow(frame.grid) === bottomComposerRow);
      expect(filled).toBeGreaterThanOrEqual(0);
      const moved: string[] = [];
      const statusRows = new Set<number>();
      for (const frame of frames.slice(filled)) {
        const composer = composerRow(frame.grid);
        if (composer >= 0 && composer !== bottomComposerRow) moved.push(`${frame.name}: composer row ${composer}`);
        const status = statusRow(frame.grid);
        if (status >= 0) statusRows.add(status);
      }
      expect(moved).toEqual([]);
      expect([...statusRows]).toHaveLength(1);
      expect(frames.some((frame) => frame.grid.some((line) => line.includes("Writing code")))).toBe(true);
      expect(frames.some((frame) => frame.grid.some((line) => line.trim().startsWith("|  ``")))).toBe(false);
      const scrollback = await session.captureFullScrollback();
      for (const section of sections) {
        expect(scrollback.split("\n").filter((line) => line.trim() === section)).toHaveLength(1);
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "idle pasted prompt taller than the viewport keeps every line in scrollback",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-tall-idle-submit-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const promptLines = [
        "TALL_PROMPT_HEAD_SENTINEL",
        ...Array.from(
          { length: 78 },
          (_, index) => `tall prompt body ${String(index + 1).padStart(2, "0")}`,
        ),
        "TALL_PROMPT_TAIL_SENTINEL",
      ];
      const hold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const heldGateway = startFakeGateway([() => heldGatewayResponse(hold)]);
      gateway = heldGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 96,
        height: 28,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-tall-idle-submit-key",
          VERCEL_OIDC_TOKEN: undefined,
          // A recording notice would add transcript rows above the prompt.
          FX_DEBUG_RECORD: undefined,
          FX_RECORD: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: heldGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.pasteText(promptLines.join("\n"));
      await session.sendKeys("Enter");
      await waitForCondition(
        () => heldGateway.requests.length === 1 && hold.started,
        "held tall idle prompt stream",
      );
      await session.waitForText("Working", TIMEOUT);
      // The preview already shows the tail, so wait for the head too.
      const scrollback = await waitForScrollback(
        session,
        (value) => value.includes(promptLines[0]!) && value.includes(promptLines.at(-1)!),
        "tall idle prompt head and tail",
        10_000,
      );
      const rows = scrollback.split("\n").map((row) => row.trimEnd());
      let previous = rows.findIndex((row) => row.includes("Run /help for commands"));
      expect(previous).toBeGreaterThanOrEqual(0);
      for (const line of promptLines) {
        const matches = rows.flatMap((row, index) => (row.endsWith(line) ? [index] : []));
        expect({ line, matches: matches.length }).toEqual({ line, matches: 1 });
        expect(matches[0]).toBeGreaterThan(previous);
        previous = matches[0];
      }

      await session.sendKeys("C-c");
      await session.waitForText("What can fx do differently?", TIMEOUT);
      expect(hold.cancelled).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "steering taller than the viewport keeps earlier rows in scrollback",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-tall-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const firstPrompt = "TALL_STEERING_FIRST_PROMPT";
      const steeringLines = [
        "TALL_STEERING_HEAD_SENTINEL",
        ...Array.from(
          { length: 78 },
          (_, index) => `tall steering body ${String(index + 1).padStart(2, "0")}`,
        ),
        "TALL_STEERING_TAIL_SENTINEL",
      ];
      const hold: HoldState = { started: false, cancelled: false };
      const continued: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const heldGateway = startFakeGateway([
        () => heldGatewayResponse(hold),
        () => heldGatewayResponse(continued),
      ]);
      gateway = heldGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        width: 96,
        height: 28,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-tall-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DEBUG_RECORD: undefined,
          FX_RECORD: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: heldGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(firstPrompt);
      await waitForCondition(
        () => heldGateway.requests.length === 1 && hold.started,
        "held turn before tall steering",
      );
      await session.waitForText("Working", TIMEOUT);
      await session.pasteText(steeringLines.join("\n"));
      await session.sendKeys("Enter");
      await waitForCondition(
        () => heldGateway.requests.length === 2 && continued.started,
        "held continuation after tall steering",
      );
      // The preview already shows the tail, so wait for the head too.
      const scrollback = await waitForScrollback(
        session,
        (value) => value.includes(steeringLines[0]!) && value.includes(steeringLines.at(-1)!),
        "tall steering head and tail",
        10_000,
      );
      const rows = scrollback.split("\n").map((row) => row.trimEnd());
      let previous = rows.findIndex((row) => row.includes("Run /help for commands"));
      expect(previous).toBeGreaterThanOrEqual(0);
      for (const line of [firstPrompt, ...steeringLines]) {
        const matches = rows.flatMap((row, index) => (row.endsWith(line) ? [index] : []));
        expect({ line, matches: matches.length }).toEqual({ line, matches: 1 });
        expect(matches[0]).toBeGreaterThan(previous);
        previous = matches[0];
      }

      await session.sendKeys("C-c");
      await session.waitForText("What can fx do differently?", TIMEOUT);
      expect(continued.cancelled).toBe(true);
      expect(heldGateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "visible assistant prefix precedes immediate steering in scrollback",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-prompt-boundary-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const tracePath = join(root, "trace.log");
      const firstResponse: HoldState = { started: false, cancelled: false };
      const secondResponse = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const splitGateway = startFakeGateway([
        () =>
          heldGatewayResponse(
            firstResponse,
            [{ type: "text-delta", id: "split_old", delta: `${SPLIT_OLD_RESPONSE}\n` }],
            [
              {
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: {
                  inputTokens: { total: 3 },
                  outputTokens: { total: 5 },
                },
              },
            ],
          ),
        () => heldGatewayResponse(secondResponse),
      ]);
      gateway = splitGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 2_000,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-prompt-boundary-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: splitGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: splitGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: splitGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,gateway,stream,worker,input,prompt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Return the first split fixture.");
      await waitForCondition(
        () => splitGateway.requests.length === 1 && firstResponse.started,
        "held first Gateway stream",
      );
      await session.waitForText("SPLIT_OLD_TAIL_FINAL", TIMEOUT);

      await session.sendLiteral(SPLIT_NEW_USER_PROMPT);
      // Enter waits until fx shows the draft. Sent sooner, fx can read the
      // text and the Enter in one read, and the tape holds no Enter frame.
      await session.waitForPane(
        (pane) => composerContains(pane, SPLIT_NEW_USER_PROMPT),
        TIMEOUT,
      );
      await session.sendKeys("Enter");
      const cutoffPane = await session.capturePane();
      expect(cutoffPane).not.toContain(
        `┋ ${SPLIT_NEW_USER_PROMPT}`,
      );
      expect(cutoffPane).toMatch(/Working|Generating/);
      const tapeFrames = await waitForTapePaintAfterEnter(tapePath, SPLIT_NEW_USER_PROMPT);
      const enterIndex = findEnterAfterSubmittedPrompt(tapeFrames, SPLIT_NEW_USER_PROMPT);
      const firstPaint = firstPaintAfter(tapeFrames, enterIndex);
      expect(firstPaint).not.toBeNull();
      const framesRoot = join(root, "steering-frames");
      execFxSync(["replay", tapePath, "--frames-dir", framesRoot], { encoding: "utf8" });
      const firstGrid = readFileSync(
        join(framesRoot, "frames", `${String(firstPaint!.last.index).padStart(4, "0")}.grid.txt`),
        "utf8",
      );
      const firstRows = firstGrid.split(/\r?\n/);
      const submittedRow = firstRows.findIndex((row) => row.includes(SPLIT_NEW_USER_PROMPT));
      const activityRow = firstRows.findIndex((row) => /Working|Generating/.test(row));
      expect(submittedRow).toBeGreaterThanOrEqual(0);
      expect(firstRows[submittedRow]).toContain("┃");
      expect(submittedRow).toBeLessThan(activityRow);
      await waitForCondition(
        () => firstResponse.cancelled,
        "visible assistant steering cancellation",
      );
      await waitForCondition(
        () => splitGateway.requests.length === 2 && secondResponse.started,
        "immediate steering Gateway stream",
      );
      const handoffScrollback = await waitForEscapedScrollback(
        session,
        (candidate) => {
          const promptIndex = candidate.lastIndexOf(SPLIT_NEW_USER_PROMPT);
          return promptIndex >= 0 && candidate.lastIndexOf("Working") > promptIndex;
        },
        "working activity after the steering user row",
        3_000,
      );
      expect(handoffScrollback.lastIndexOf("Working")).toBeGreaterThan(
        handoffScrollback.lastIndexOf(SPLIT_NEW_USER_PROMPT),
      );

      const rawScrollback = await waitForEscapedScrollback(
        session,
        (candidate) => {
          const promptIndex = candidate.lastIndexOf(SPLIT_NEW_USER_PROMPT);
          if (promptIndex < 0) return false;
          const finalTailIndex = candidate.lastIndexOf("SPLIT_OLD_TAIL_FINAL");
          return finalTailIndex >= 0 && finalTailIndex < promptIndex;
        },
        "old assistant final tail before the next user prompt",
        SPLIT_BOUNDARY_WAIT_TIMEOUT,
      );
      const scrollback = await session.captureFullScrollback();
      const promptIndex = rawScrollback.lastIndexOf(SPLIT_NEW_USER_PROMPT);
      expect(promptIndex).toBeGreaterThanOrEqual(0);

      const finalTailIndex = rawScrollback.lastIndexOf("SPLIT_OLD_TAIL_FINAL");
      expect(finalTailIndex).toBeGreaterThanOrEqual(0);
      expect(finalTailIndex).toBeLessThan(promptIndex);
      expect(countOccurrences(rawScrollback, SPLIT_NEW_USER_PROMPT)).toBe(1);

      expect(splitGateway.requests[1]!.body).toContain("<user_steering>");
      expect(splitGateway.requests[1]!.body).toContain(SPLIT_NEW_USER_PROMPT);
      const trace = readFileSync(tracePath, "utf8");
      expect(scrollback).toContain("SPLIT_OLD_TAIL_FINAL");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(existsSync(tracePath)).toBe(true);
      expect(
        execFxSync(["replay", tapePath, "--json"], {
          encoding: "utf8",
        }),
      ).not.toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    SPLIT_BOUNDARY_TEST_TIMEOUT,
  );

  test(
    "multiline steering survives retained history recovery after tool completion",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-retained-history-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const startPath = join(workspace, "started");
      const releasePath = join(workspace, "release");
      const effectPath = join(workspace, "effect");
      const yieldHeldPath = join(root, "yield-held");
      const yieldReleasePath = join(root, "yield-release");
      const finalText = "RETAINED_HISTORY_COMPLETE";
      const lines = [
        "RETAINED_FIRST adjust the header",
        "RETAINED_MIDDLE remove the footer",
        "RETAINED_LAST keep the labels concise",
      ];
      const steering = lines.join("\n");
      const finalHold: HoldState = { started: false, cancelled: false };
      const requestHold: HoldState = { started: false, cancelled: false };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(
        join(workspace, "check.sh"),
        "printf started > started\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf once >> effect\n",
      );
      let requestCount = 0;
      const recoveryGateway = startDynamicFakeGateway((body) => {
        requestCount++;
        if (body.includes("RETAINED_FIRST")) {
          return heldGatewayResponse(finalHold, [], [
            { type: "text-delta", id: "recovery_done", delta: finalText },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]);
        }
        if (requestCount === 1) {
          return fakeGatewaySse([
            {
              type: "text-delta",
              id: "recovery_history",
              delta: Array.from(
                { length: 6_000 },
                (_, index) => "History row " + index + ": previous implementation work.",
              ).join("\n"),
            },
            {
              type: "tool-call",
              toolCallId: "retained_command",
              toolName: "shell",
              input: { request: { action: "run", command: "sh check.sh", profile: "clean", yield_time_ms: 1_000 } },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return heldGatewayResponse(requestHold);
      });
      gateway = recoveryGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 103,
        height: 26,
        minimumHistoryLines: 10_000,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-retained-history-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: recoveryGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: recoveryGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: recoveryGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,scroll,frame_schedule",
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TEST_SHELL_YIELD_HELD: yieldHeldPath,
          FX_TEST_SHELL_YIELD_RELEASE: yieldReleasePath,
        },
      });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the prepared check.");
        await waitForPath(startPath, TIMEOUT);
        // The yield's row change must rewrite a row a frame has committed, so
        // the yield waits for the test, and typing waits for the row: a key
        // cancels the frame fx is building.
        await waitForPath(yieldHeldPath, TIMEOUT);
        await session.waitForText("● Running sh check.sh", TIMEOUT);
        for (let index = 0; index < lines.length; index++) {
          if (index > 0) await session.sendKeys("M-Enter");
          for (const character of lines[index]!) {
            session.sendLiteralImmediate(character);
            await Bun.sleep(3);
          }
        }
        writeFileSync(yieldReleasePath, "go");
        await waitForCondition(
          () => readFileSync(tracePath, "utf8").includes("reason=lifecycle_status_replacement"),
          "completed tool status replacement",
        );
        session.sendKeysImmediate(["Enter"]);
        await waitForCondition(() => finalHold.started, "accepted steering response");
        await waitForCondition(
          () => {
            const trace = readFileSync(tracePath, "utf8");
            const consumed = trace.indexOf("event=prompt_steering_consumed");
            return consumed >= 0 && trace.slice(consumed).includes("body_disposition=retain_committed");
          },
          "retained frame after steering adoption",
        );
        writeFileSync(releasePath, "go");
        // The shell's >> creates the file before printf writes in it, so wait
        // for the text, not only for the file.
        await waitForFileState(effectPath, (state) => (state ?? "").includes("once"), {
          timeoutMs: TIMEOUT,
          describe: "the text once",
        });
        finalHold.release?.();
        await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        const scrollback = await session.captureFullScrollback();
        for (const line of lines) expect(countOccurrences(scrollback, line)).toBe(1);
        expect(scrollback).toContain("History row 5999");
        expect(readFileSync(effectPath, "utf8")).toBe("once");
        const continued = recoveryGateway.requests.filter((request) => request.body.includes("RETAINED_FIRST"));
        expect(continued).toHaveLength(1);
        const prompt = contentText(parseGatewayRequest(continued[0]!.body).prompt);
        expect(prompt).toContain(steering);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(execFxSync(["replay", tapePath, "--frames"], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 })).toContain(finalText);
        expect(session.isPaneAlive()).toBe(true);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        writeFileSync(yieldReleasePath, "go");
        writeFileSync(releasePath, "go");
        finalHold.release?.();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "cancelled buffered assistant tail stays before steering and the next answer",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steering-late-tail-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const firstResponse: HoldState = { started: false, cancelled: false };
      const visiblePrefix = "CANCELLED_RESPONSE_VISIBLE_PREFIX";
      const bufferedTail = "CANCELLED_RESPONSE_BUFFERED_TAIL";
      const steering = "Replace the cancelled response with the short corrected answer.";
      const finalText = "STEERED_RESPONSE_FRESH";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const lateTailGateway = startFakeGateway([
        () =>
          heldGatewayResponse(firstResponse, [{
            type: "text-delta",
            id: "cancelled_response",
            // The space ends the open line's word, so the tail shows it.
            delta: `${visiblePrefix}\n\n${bufferedTail} `,
          }]),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = lateTailGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 2_000,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-steering-late-tail-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: lateTailGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: lateTailGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: lateTailGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,gateway,stream,worker,input,prompt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Start the cancelled response fixture.");
      await session.waitForText(visiblePrefix, TIMEOUT);
      await session.waitForText(bufferedTail, TIMEOUT);
      const beforeSteering = await session.captureFullScrollback();
      expect(beforeSteering.indexOf(bufferedTail)).toBeGreaterThan(
        beforeSteering.indexOf(visiblePrefix),
      );

      await session.sendText(steering);
      await waitForScrollback(
        session,
        (candidate) => candidate.split("\n").some((line) => line.trim() === finalText),
        "fresh steered assistant response",
      );
      await waitForCondition(
        () => lateTailGateway.requests.length === 2,
        "steered response request",
      );

      const scrollback = await session.captureFullScrollback();
      const visibleIndex = scrollback.lastIndexOf(visiblePrefix);
      const tailIndex = scrollback.lastIndexOf(bufferedTail);
      const steeringIndex = scrollback.lastIndexOf(steering);
      const finalIndex = scrollback.lastIndexOf(finalText);
      expect(visibleIndex).toBeGreaterThanOrEqual(0);
      expect(tailIndex).toBeGreaterThan(visibleIndex);
      expect(steeringIndex).toBeGreaterThan(tailIndex);
      expect(finalIndex).toBeGreaterThan(steeringIndex);
      expect(scrollback.slice(steeringIndex)).not.toContain(bufferedTail);

      const lines = scrollback.split("\n").map((line) => line.trimEnd());
      const steeringLine = lines.findIndex((line) => line.includes(steering));
      const finalLine = lines.findIndex((line, index) =>
        index > steeringLine && line.includes(finalText)
      );
      expect(steeringLine).toBeGreaterThanOrEqual(0);
      expect(finalLine).toBeGreaterThan(steeringLine);
      expect(
        lines.slice(steeringLine + 1, finalLine).some((line) => line.trim() === ""),
      ).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "steering waits across streamed tool handoff before authoritative start",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steering-tool-handoff-")));
      const home = join(root, "home");
      const workspacePath = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      const toolHandoff: HoldState = { started: false, cancelled: false };
      const toolOutput = "TOOL_HANDOFF_EXECUTED";
      const steering = "Respond exactly TOOL_HANDOFF_STEERING_COMPLETE.";
      const finalText = "TOOL_HANDOFF_STEERING_COMPLETE";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);

      const handoffGateway = startFakeGateway([
        () => heldGatewayResponse(
          toolHandoff,
          [
            { type: "tool-input-start", id: "handoff_tool", toolName: "shell" },
            { type: "text-start", id: "handoff_text" },
            {
              type: "text-delta",
              id: "handoff_text",
              delta: "Preparing the tool handoff.",
            },
          ],
          [
            { type: "text-end", id: "handoff_text" },
            { type: "tool-input-end", id: "handoff_tool" },
            {
              type: "tool-call",
              toolCallId: "handoff_tool",
              toolName: "shell",
              input: {
                request: {
                  action: "run",
                  yield_time_ms: 30_000,
                  timeout_ms: 30_000,
                  command: `printf ${toolOutput}`,
                },
              },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
              usage: {
                inputTokens: { total: 11 },
                outputTokens: { total: 17 },
              },
            },
          ],
        ),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = handoffGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        minimumHistoryLines: 500,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-steering-tool-handoff-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: handoffGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: handoffGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: handoffGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt",
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the streamed tool handoff fixture.");
      await waitForCondition(
        () => handoffGateway.requests.length === 1 && toolHandoff.started,
        "held tool handoff response",
      );
      await session.waitForText("Generating", TIMEOUT);

      await session.sendText(steering);
      const pendingPane = await session.waitForSteadyPane(
        (pane) => pane.includes(`┋ ${steering}`),
        TIMEOUT,
      );
      expect(toolHandoff.cancelled).toBe(false);
      expect(pendingPane).toContain(`┋ ${steering}`);
      expect(pendingPane).not.toContain("Esc to steer now");
      expect(handoffGateway.requests).toHaveLength(1);

      toolHandoff.release?.();
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => handoffGateway.requests.length === 2,
        "steering request after tool handoff",
      );

      const continuedBody = handoffGateway.requests[1]!.body;
      expect(continuedBody.indexOf(toolOutput)).toBeGreaterThanOrEqual(0);
      expect(continuedBody.indexOf(steering)).toBeGreaterThan(
        continuedBody.indexOf(toolOutput),
      );
      expect(continuedBody).toContain("<user_steering>");
      expect(await session.captureFullScrollback()).not.toContain("Cancelled");
      expect(readFileSync(tracePath, "utf8")).toContain(
        "event=prompt_steering_consumed",
      );
      const replay = replayTape(tapePath, ["--frames"]);
      expect(replay).toContain(finalText);
      expect(replay).not.toContain("Cancelled");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "ordinary Enter keeps pending steering visible through narrow resize",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-cooperative-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-steering-tool");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const command =
        `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; ` +
        "printf COOPERATIVE_TOOL_DONE";
      const firstSteering = "FIRST_BEGIN what is this\nLockfile failed policy check\nHIDDEN_STEERING_TAIL keep the entire message";
      const secondSteering = "SECOND_BEGIN keep the answer concise while preserving its result SECOND_END";
      const thirdSteering = "THIRD_BEGIN mention the completed command before the conclusion THIRD_END";
      const finalText = "COOPERATIVE_STEERING_COMPLETE";
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("cooperative_steering_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command,
          },
        }),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-cooperative-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the cooperative steering fixture.");
      await session.waitForText("Running sleep, printf", TIMEOUT);
      await session.pasteText(firstSteering);
      await session.sendKeys("Enter");
      await session.sendText(secondSteering);
      await session.sendText(thirdSteering);
      const pendingPane = await session.waitForAllText(
        [
          "┋ FIRST_BEGIN what is this",
          "┋ Lockfile failed policy check…",
          `┋ ${secondSteering}`,
          `┋ ${thirdSteering}`,
        ],
        TIMEOUT,
      );
      expect(pendingPane).toContain("┋ FIRST_BEGIN what is this");
      expect(pendingPane).toContain("┋ Lockfile failed policy check…");
      expect(pendingPane).not.toContain("HIDDEN_STEERING_TAIL");
      expect(pendingPane).not.toContain("\\x0a");
      expect(pendingPane).toContain(`┋ ${secondSteering}`);
      expect(pendingPane).toContain(`┋ ${thirdSteering}`);
      expect(pendingPane.indexOf("FIRST_BEGIN")).toBeLessThan(
        pendingPane.indexOf(secondSteering),
      );
      expect(pendingPane.indexOf(secondSteering)).toBeLessThan(
        pendingPane.indexOf(thirdSteering),
      );
      expect(pendingPane).not.toContain("Esc to steer now");
      const pendingLines = pendingPane.split("\n");
      const pendingComposer = pendingLines.findLastIndex(isComposerLine);
      const pendingSteering = pendingLines.findLastIndex((line) =>
        line.trimStart().startsWith("┋ ")
      );
      expect(pendingComposer - pendingSteering).toBe(2);
      expect(pendingLines[pendingSteering + 1]!.trim()).toBe("");
      expect(pendingPane).not.toContain("Waiting for tool");
      expect(pendingPane).not.toContain("pending message");
      expect(pendingPane).not.toContain("queued 1");
      expect(steeringGateway.requests).toHaveLength(1);

      await session.resizeWindow(60, 16);
      const narrowPane = await session.capturePane();
      for (const marker of [
        "FIRST_BEGIN",
        "Lockfile failed policy check…",
        "SECOND_BEGIN",
        "SECOND_END",
        "THIRD_BEGIN",
        "THIRD_END",
      ]) {
        expect(narrowPane).toContain(marker);
      }
      expect(narrowPane).not.toContain("Esc to steer now");
      const narrowLines = narrowPane.split("\n");
      expect(
        narrowLines.filter((line) => line.trimStart().startsWith("┋ ")),
      ).toHaveLength(6);
      const narrowComposer = narrowLines.findLastIndex(isComposerLine);
      const narrowSteering = narrowLines.findLastIndex((line) =>
        line.trimStart().startsWith("┋ ")
      );
      expect(narrowComposer - narrowSteering).toBe(2);
      expect(narrowLines[narrowSteering + 1]!.trim()).toBe("");
      expect(narrowPane).not.toContain("queued message");
      await session.resizeWindow(120, 40);

      writeFileSync(releasePath, "release\n");
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => steeringGateway.requests.length === 2,
        "cooperative steering request",
      );

      const continuedBody = steeringGateway.requests[1]!.body;
      const trace = readFileSync(tracePath, "utf8");
      expect(continuedBody.indexOf("COOPERATIVE_TOOL_DONE")).toBeGreaterThanOrEqual(0);
      expect(continuedBody.indexOf(JSON.stringify(firstSteering).slice(1, -1))).toBeGreaterThan(
        continuedBody.indexOf("COOPERATIVE_TOOL_DONE"),
      );
      expect(continuedBody.indexOf(secondSteering)).toBeGreaterThan(
        continuedBody.indexOf(JSON.stringify(firstSteering).slice(1, -1)),
      );
      expect(continuedBody.indexOf(thirdSteering)).toBeGreaterThan(
        continuedBody.indexOf(secondSteering),
      );
      expect(continuedBody).toContain("live user update");
      expect(trace).toContain("event=prompt_steering_consumed");
      const fullScrollback = await session.captureFullScrollback();
      expect(fullScrollback).toContain("HIDDEN_STEERING_TAIL");
      expect(fullScrollback).not.toContain("\\x0a");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "queued steering rows cut at a run of spaces end at their last word",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steering-space-run-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "steering.fxtape");
      const releasePath = join(workspace, ".release-steering-tool");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // Short enough to stay on one row at 20 columns, so the wait finds it.
      const finalText = "STEER_DONE";
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("space_run_steering_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command: `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; printf done`,
          },
        }),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 20,
        height: 30,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-space-run-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("go");
      await session.waitForText("Running", TIMEOUT);
      // At 20 columns a queued row has 18 columns of text after "┋ ".
      // The run crosses the cut.
      await session.sendText("aaaaaaaaaaaaaaaaa  bbbb");
      // The run comes before the last space that fits.
      await session.sendText("mmmmmmmmmm  nnnnnnnnnn");
      // The run crosses the cut, and a line break follows it.
      await session.pasteText("ppppppppppppppppp  \nqqqq");
      await session.sendKeys("Enter");
      const firstRows = ["┋ aaaaaaaaaaaaaaaaa", "┋ mmmmmmmmmm", "┋ ppppppppppppppppp"];
      await session.waitForPane((pane) => firstRows.every((row) => pane.includes(row)), TIMEOUT);
      writeFileSync(releasePath, "release\n");
      await session.waitForText(finalText, TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

      // The tape is whole only after fx exits. Each first row ends at its
      // last word: the byte after the word starts an escape, not a space.
      const drawn = Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString();
      for (const row of firstRows) {
        const after = [...drawn.matchAll(new RegExp(`${row}(.)`, "gs"))].map((match) => match[1]);
        expect(after.length).toBeGreaterThan(0);
        expect(after.filter((next) => next !== "\x1b")).toEqual([]);
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "rich steering waits for the running tool and hands off without queue UI",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-rich-steering-tool-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-rich-steering-tool");
      const imagePath = join(workspace, "steering-image.png");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      copyFileSync(join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"), imagePath);
      const expectedImageData = readFileSync(imagePath).toString("base64");
      const command =
        `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; ` +
        "printf RICH_STEERING_TOOL_DONE";
      const steering = "Use the attached image after this command finishes.";
      const finalText = "RICH_STEERING_HANDOFF_COMPLETE";
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("rich_steering_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command,
          },
        }),
        fakeGatewayFinalText(finalText),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["vision", "file-input", "tool-use"] }],
      });
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-rich-steering-tool-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${steeringGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the rich steering tool fixture.");
      await session.waitForText("Running sleep, printf", TIMEOUT);
      await session.sendText(`/image ${imagePath}`);
      await session.waitForText("attached image: steering-image.png", TIMEOUT);
      await session.sendText(steering);
      const pendingPane = await session.waitForAllText(["┋", steering], TIMEOUT);
      expect(pendingPane).toContain(steering);
      expect(pendingPane).not.toContain("Esc to steer now");
      expect(steeringGateway.requests).toHaveLength(1);

      writeFileSync(releasePath, "release\n");
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => steeringGateway.requests.length === 2,
        "rich steering handoff request",
      );

      const continuedBody = steeringGateway.requests[1]!.body;
      const continuedRequest = JSON.parse(continuedBody) as {
        prompt: Array<{ role?: string; content?: unknown }>;
      };
      const continuedUser = continuedRequest.prompt.filter((message) =>
        message.role === "user"
      ).at(-1);
      expect(continuedUser).toBeDefined();
      expect(Array.isArray(continuedUser!.content)).toBe(true);
      const continuedParts = continuedUser!.content as Array<Record<string, unknown>>;
      expect(continuedParts.filter((part) => part.type === "file")).toEqual([{
        type: "file",
        mediaType: "image/png",
        data: { type: "data", data: expectedImageData },
      }]);
      expect(continuedBody).toContain("RICH_STEERING_TOOL_DONE");
      expect(continuedBody).toContain("<user_steering>");
      expect(continuedBody).toContain(steering);
      expect(continuedBody).not.toContain("<turn_aborted>");
      expect(continuedBody).not.toContain(
        "The previous response ended before completion.",
      );
      expect(continuedBody).not.toContain("Interrupted by user after completing");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("outcome_kind=steering_handoff");
      const scrollback = await session.captureFullScrollback();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "failed tool result precedes pending steering",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-failed-tool-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-failed-steering-tool");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const command =
        `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; ` +
        "printf FAILED_TOOL_STEERING_RESULT; exit 7";
      const steering = "Respond exactly FAILED_TOOL_STEERING_COMPLETE.";
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("failed_steering_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command,
          },
        }),
        fakeGatewayFinalText("FAILED_TOOL_STEERING_COMPLETE"),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-failed-tool-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the failed steering tool fixture.");
      await session.waitForText("Running sleep, printf", TIMEOUT);
      await session.sendText(steering);
      await session.waitForText(`┋ ${steering}`, TIMEOUT);
      expect(steeringGateway.requests).toHaveLength(1);

      writeFileSync(releasePath, "release\n");
      await session.waitForText("FAILED_TOOL_STEERING_COMPLETE", TIMEOUT);
      await waitForCondition(
        () => steeringGateway.requests.length === 2,
        "failed tool steering request",
      );

      const continuedBody = steeringGateway.requests[1]!.body;
      expect(continuedBody.indexOf("FAILED_TOOL_STEERING_RESULT")).toBeGreaterThanOrEqual(0);
      expect(continuedBody.indexOf(steering)).toBeGreaterThan(
        continuedBody.indexOf("FAILED_TOOL_STEERING_RESULT"),
      );
      expect(continuedBody).toContain("<user_steering>");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=prompt_steering_consumed");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  for (const tty of [false, true]) test(
    `steering moves a running command to the background without stopping it with tty=${tty}`,
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steering-background-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const releasePath = join(workspace, ".release-background-steering-tool");
      const finishedPath = join(workspace, "background-finished");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const command =
        `while [ ! -f ${JSON.stringify(releasePath)} ]; do sleep 0.05; done; ` +
        `printf BACKGROUND_STEERING_TOOL_DONE > ${JSON.stringify(finishedPath)}`;
      const steering = "Look at the config while that command runs.";
      const finalText = "BACKGROUND_STEERING_COMPLETE";
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("background_steering_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            tty,
            command,
          },
        }),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-background-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt",
        },
      });

      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the background steering fixture.");
        await session.waitForText("Running sleep, printf", TIMEOUT);
        await session.sendText(steering);

        // The turn takes the steering while the command still waits for its
        // release, well before the command's 30 s wait would end.
        await session.waitForText(finalText, TIMEOUT);
        await waitForCondition(
          () => steeringGateway.requests.length === 2,
          "steering request while the command runs",
        );
        expect(existsSync(finishedPath)).toBe(false);
        // The command has no exit status yet, so its row must not read "Ran".
        const backgroundScrollback = await session.captureFullScrollback();
        expect(backgroundScrollback).toContain("Still running sleep, printf");
        expect(backgroundScrollback).not.toContain("Ran sleep, printf");
        const continuedBody = steeringGateway.requests[1]!.body;
        expect(continuedBody).toContain("<user_steering>");
        expect(continuedBody).toContain(steering);
        expect(continuedBody.indexOf("steering_notice")).toBeLessThan(
          continuedBody.indexOf(steering),
        );
        // The shell result reports the command running under its session,
        // with no exit status yet.
        const toolMessages = (parseGatewayRequest(continuedBody).prompt as Array<{
          role?: string;
          content?: unknown;
        }>).filter((message) => message.role === "tool");
        expect(toolMessages).toHaveLength(1);
        const toolResult = JSON.stringify(toolMessages[0]!.content);
        expect(toolResult).toContain("steering_notice");
        expect(toolResult).toContain("keeps running");
        expect(toolResult).toContain("session_id");
        expect(toolResult).toContain("running");
        expect(toolResult).not.toContain("exit_code");
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).toContain("event=steering_tool_yield_requested");
        expect(trace).toContain("event=prompt_steering_consumed");
        expect(trace).not.toContain("event=cancel_requested");

        // The command was never stopped: released, it runs to its end. The
        // shell creates the file before printf writes to it, so the test
        // waits for the text, not the file.
        writeFileSync(releasePath, "release\n");
        const finishedText = () => (existsSync(finishedPath) ? readFileSync(finishedPath, "utf8") : "");
        await waitForCondition(
          () => finishedText() === "BACKGROUND_STEERING_TOOL_DONE",
          "background command completion",
        );
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(session.isAlive()).toBe(true);
        expect(session.isPaneAlive()).toBe(true);
      } finally {
        writeFileSync(releasePath, "release\n");
      }
    },
    TIMEOUT * 2,
  );

  for (const tty of [false, true]) test(
    `Escape stops a command that steering moved to the background with tty=${tty}`,
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steered-escape-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPath = join(workspace, "steered-escape-tool.pid");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const steering = "Check the config while that command runs.";
      // The shell becomes `sleep`, so the pid it writes is the command's own.
      const command = `printf %s $$ > ${JSON.stringify(pidPath)}; exec sleep 90`;
      // The turn's next step stays open, so the Escape pair cancels the same
      // turn whose steering moved the command to the background.
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("steered_escape_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            tty,
            command,
          },
        }),
        () => heldGatewayResponse(hold),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-steered-escape-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell",
        },
      });

      let commandPid = 0;
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the steered escape fixture.");
        await session.waitForText("Running printf", TIMEOUT);
        await waitForCondition(
          () => existsSync(pidPath) && readTrimmed(pidPath) !== "",
          "steered escape command pid",
        );
        commandPid = Number(readTrimmed(pidPath));
        expect(isProcessAlive(commandPid)).toBe(true);
        await session.sendText(steering);

        // Steering returns the command running, and the turn goes on to its
        // next step with the steering while the command keeps running.
        await waitForCondition(
          () => steeringGateway.requests.length === 2 && hold.started,
          "steering request while the command runs",
        );
        const continuedBody = steeringGateway.requests[1]!.body;
        expect(continuedBody).toContain("steering_notice");
        expect(continuedBody).toContain(steering);
        expect(isProcessAlive(commandPid)).toBe(true);

        await session.sendInterruptEscapePair(TIMEOUT);
        await waitForCondition(() => hold.cancelled, "held steering request cancellation");
        // The cancel stops the command steering detached in this turn.
        await waitForCondition(
          () => !isProcessAlive(commandPid),
          "steering-detached command exit after Escape",
        );
        await waitForCondition(
          () => {
            const trace = readFileSync(tracePath, "utf8");
            return /stopping steering-detached command session_id=\S+ turn_id=\d+ reason=turn_cancelled/.test(trace) &&
              trace.includes("outcome_kind=interrupted");
          },
          "steering-detached stop trace",
        );
        expect(steeringGateway.requests).toHaveLength(2);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(session.isAlive()).toBe(true);
        expect(session.isPaneAlive()).toBe(true);
      } finally {
        if (commandPid > 0 && isProcessAlive(commandPid)) process.kill(commandPid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "Escape stops steered commands that ignore SIGTERM together, after the turn ends",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-stubborn-escape-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPaths = [join(workspace, "stubborn-1.pid"), join(workspace, "stubborn-2.pid")];
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // The shell and its `sleep` ignore SIGTERM, SIGHUP and SIGINT, so the
      // tty stop of each waits out its whole grace, about 3 s.
      const stubborn = (path: string) =>
        `trap '' TERM HUP INT; printf %s $$ > ${JSON.stringify(path)}; while :; do sleep 1; done`;
      const run = (id: string, path: string) => ({
        type: "tool-call",
        toolCallId: id,
        toolName: "shell",
        input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, tty: true, command: stubborn(path) } },
      });
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        fakeGatewaySse([
          run("stubborn_tool_1", pidPaths[0]!),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewaySse([
          run("stubborn_tool_2", pidPaths[1]!),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        () => heldGatewayResponse(hold),
        fakeGatewayFinalText("NEXT_PROMPT_DONE"),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-stubborn-escape-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell",
        },
      });

      const pids: number[] = [];
      const pidWritten = (path: string) => existsSync(path) && readTrimmed(path) !== "";
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the stubborn escape fixture.");
        // Detach each command in its own step of the same turn so both stay
        // tracked as steering-detached when Escape ends the turn.
        await waitForCondition(() => pidWritten(pidPaths[0]!), "first stubborn command pid");
        await session.sendText("Check the first config while that command runs.");
        await waitForCondition(() => pidWritten(pidPaths[1]!), "second stubborn command pid");
        await session.sendText("Check the second config while both commands run.");
        await waitForCondition(
          () => pidPaths.every(pidWritten) && steeringGateway.requests.length === 3 && hold.started,
          "steering request while both commands run",
        );
        pids.push(...pidPaths.map((path) => Number(readTrimmed(path))));
        expect(pids.every(isProcessAlive)).toBe(true);
        const continued = steeringGateway.requests[2]!.body;
        expect(continued.match(/steering_notice/g) ?? []).toHaveLength(2);

        await session.sendInterruptEscapePair(TIMEOUT);
        const escaped = Date.now();
        await session.waitForText("Cancelled · What can fx do differently?", TIMEOUT);
        // The stops run in the background, so the next prompt starts while
        // the commands still run.
        await session.sendText("Send the next request.");
        await waitForCondition(() => steeringGateway.requests.length === 4, "next request after Escape", TIMEOUT);
        const nextRequestMs = Date.now() - escaped;
        expect(pids.some(isProcessAlive)).toBe(true);
        await session.waitForText("NEXT_PROMPT_DONE", TIMEOUT);

        // Both are stopped, by force in the end.
        await waitForCondition(() => !pids.some(isProcessAlive), "stubborn command exits after Escape", TIMEOUT);
        const finishedStops = () => new Set([...readFileSync(tracePath, "utf8").matchAll(
          /\[shell\] (?:stopped steering-detached command session_id=(\S+) force=\S+ ended=true|steering-detached command stop failed session_id=(\S+))/g,
        )].map((match) => match[1] ?? match[2])).size;
        await waitForCondition(() => finishedStops() === 2, "both stops finished");
        // Each stop waited out its graceful time, and they waited together.
        // The next request came well before the stops' total, which it used
        // to wait for.
        const stops = new Map<string, { start: number; end: number }>();
        for (const [, at, verb, id] of readFileSync(tracePath, "utf8").matchAll(
          /^(\d+) \[shell\] (stopping|stopped) steering-detached command session_id=(\S+)/gm,
        )) {
          const stop = stops.get(id!) ?? { start: Number(at), end: Number(at) };
          if (verb === "stopped") stop.end = Number(at);
          stops.set(id!, stop);
        }
        const [first, second] = [...stops.values()].sort((a, b) => a.start - b.start);
        expect(stops.size).toBe(2);
        const totalStopMs = first!.end - first!.start + second!.end - second!.start;
        expect(totalStopMs).toBeGreaterThan(2_000);
        expect(nextRequestMs).toBeLessThan(totalStopMs * 0.8);
        expect(second!.start).toBeLessThan(first!.end);
        await waitForCondition(
          () => /steering-detached command stops done turn_id=\d+ count=2/.test(readFileSync(tracePath, "utf8")),
          "steering-detached stops done",
        );
        const trace = readFileSync(tracePath, "utf8");
        expect(trace.match(/stopping steering-detached command /g) ?? []).toHaveLength(2);
        // The finish event's trace line marks the report, before the stops
        // end, not after them.
        const finishEventAt = trace.search(/finish_event_emitted/);
        expect(finishEventAt).toBeGreaterThan(-1);
        expect(finishEventAt).toBeLessThan(trace.search(/stopped steering-detached command /));
        expect(finishEventAt).toBeLessThan(trace.search(/steering-detached command stops done/));
        expect(steeringGateway.requests).toHaveLength(4);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(session.isAlive()).toBe(true);
        expect(session.isPaneAlive()).toBe(true);
      } finally {
        for (const pid of pids) if (isProcessAlive(pid)) process.kill(pid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "quitting while steered commands stop after Escape exits cleanly and ends them",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-stubborn-quit-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPaths = [join(workspace, "stubborn-1.pid"), join(workspace, "stubborn-2.pid")];
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const stubborn = (path: string) =>
        `trap '' TERM HUP INT; printf %s $$ > ${JSON.stringify(path)}; while :; do sleep 1; done`;
      const run = (id: string, path: string) => ({
        type: "tool-call",
        toolCallId: id,
        toolName: "shell",
        input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, tty: true, command: stubborn(path) } },
      });
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        fakeGatewaySse([
          run("stubborn_quit_1", pidPaths[0]!),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewaySse([
          run("stubborn_quit_2", pidPaths[1]!),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        () => heldGatewayResponse(hold),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-stubborn-quit-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell",
        },
      });

      const pids: number[] = [];
      const pidWritten = (path: string) => existsSync(path) && readTrimmed(path) !== "";
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the stubborn quit fixture.");
        await waitForCondition(() => pidWritten(pidPaths[0]!), "first stubborn command pid");
        await session.sendText("Check the first config while that command runs.");
        await waitForCondition(() => pidWritten(pidPaths[1]!), "second stubborn command pid");
        await session.sendText("Check the second config while both commands run.");
        await waitForCondition(
          () => pidPaths.every(pidWritten) && steeringGateway.requests.length === 3 && hold.started,
          "steering request while both commands run",
        );
        pids.push(...pidPaths.map((path) => Number(readTrimmed(path))));

        await session.sendInterruptEscapePair(TIMEOUT);
        await session.waitForText("Cancelled · What can fx do differently?", TIMEOUT);
        await waitForCondition(
          () => (readFileSync(tracePath, "utf8").match(/stopping steering-detached command /g) ?? []).length === 2,
          "both stops started",
        );
        // Quit while the stops still wait on the commands. Shutdown cuts the
        // stops short and ends the commands itself.
        expect(pids.every(isProcessAlive)).toBe(true);
        await session.sendKeys("C-c");
        await session.waitForText("press ctrl+c again to exit", TIMEOUT);
        await session.sendKeys("C-c");
        await session.waitForSessionEnd(TIMEOUT);
        expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await waitForCondition(() => !pids.some(isProcessAlive), "stubborn commands end with fx");
      } finally {
        for (const pid of pids) if (isProcessAlive(pid)) process.kill(pid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "closing an instance while its steered commands stop after Escape still ends them",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-stubborn-close-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPaths = [join(workspace, "stubborn-1.pid"), join(workspace, "stubborn-2.pid")];
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const stubborn = (path: string) =>
        `trap '' TERM HUP INT; printf %s $$ > ${JSON.stringify(path)}; while :; do sleep 1; done`;
      const run = (id: string, path: string) => ({
        type: "tool-call",
        toolCallId: id,
        toolName: "shell",
        input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, tty: true, command: stubborn(path) } },
      });
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        fakeGatewaySse([
          run("stubborn_close_1", pidPaths[0]!),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewaySse([
          run("stubborn_close_2", pidPaths[1]!),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        () => heldGatewayResponse(hold),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-stubborn-close-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell,host",
        },
      });

      const pids: number[] = [];
      const pidWritten = (path: string) => existsSync(path) && readTrimmed(path) !== "";
      try {
        // The commands run in a second instance, which the test closes.
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the stubborn close fixture.");
        await waitForCondition(() => pidWritten(pidPaths[0]!), "first stubborn command pid");
        await session.sendText("Check the first config while that command runs.");
        await waitForCondition(() => pidWritten(pidPaths[1]!), "second stubborn command pid");
        await session.sendText("Check the second config while both commands run.");
        await waitForCondition(
          () => pidPaths.every(pidWritten) && steeringGateway.requests.length === 3 && hold.started,
          "steering request while both commands run",
        );
        pids.push(...pidPaths.map((path) => Number(readTrimmed(path))));

        await session.sendInterruptEscapePair(TIMEOUT);
        await session.waitForText("Cancelled · What can fx do differently?", TIMEOUT);
        await waitForCondition(
          () => (readFileSync(tracePath, "utf8").match(/stopping steering-detached command /g) ?? []).length === 2,
          "both stops started",
        );
        // Close the instance while the stops still wait on the commands.
        expect(pids.every(isProcessAlive)).toBe(true);
        const closedAt = Date.now();
        await session.sendText("/close");
        await waitForCondition(() => readFileSync(tracePath, "utf8").includes("event=instance_closed"), "instance closed");
        // fx still runs, and the close ended both commands through their
        // stops.
        await waitForCondition(() => !pids.some(isProcessAlive), "stubborn commands end after the close", TIMEOUT);
        expect(session.isAlive()).toBe(true);
        // The last stop writes its lines just after its command ends.
        const doneLine = /^(\d+) \[shell\] steering-detached command stops done turn_id=\d+ count=2/m;
        await waitForCondition(() => doneLine.test(readFileSync(tracePath, "utf8")), "stops done after the close");
        const trace = readFileSync(tracePath, "utf8");
        const done = doneLine.exec(trace);
        expect(closedAt).toBeLessThan(Number(done![1]));
        const ended = new Set([...trace.matchAll(
          /\[shell\] stopped steering-detached command session_id=(\S+) force=\S+ ended=true/g,
        )].map((match) => match[1]));
        expect(ended.size).toBe(2);
        expect(trace).not.toContain("steering-detached command stop failed");

        await session.waitForComposer(TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        for (const pid of pids) if (isProcessAlive(pid)) process.kill(pid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "closing an instance during a turn with steered commands stops them together",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-stubborn-close-running-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPaths = [1, 2, 3, 4].map((n) => join(workspace, `stubborn-${n}.pid`));
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const stubborn = (path: string) =>
        `trap '' TERM HUP INT; printf %s $$ > ${JSON.stringify(path)}; while :; do sleep 1; done`;
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        ...pidPaths.map((path, index) => fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: `stubborn_running_${index + 1}`,
            toolName: "shell",
            input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, tty: true, command: stubborn(path) } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ])),
        () => heldGatewayResponse(hold),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-stubborn-close-running-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell,host",
        },
      });

      const pids: number[] = [];
      const pidWritten = (path: string) => existsSync(path) && readTrimmed(path) !== "";
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the stubborn running-close fixture.");
        for (const [index, path] of pidPaths.entries()) {
          await waitForCondition(() => pidWritten(path), `stubborn command pid ${index + 1}`);
          await session.sendText(`Check config ${index + 1} while that command runs.`);
        }
        await waitForCondition(
          () => pidPaths.every(pidWritten) && steeringGateway.requests.length === pidPaths.length + 1 && hold.started,
          "steering request while the commands run",
        );
        pids.push(...pidPaths.map((path) => Number(readTrimmed(path))));
        expect(pids.every(isProcessAlive)).toBe(true);

        // Close the instance while its turn still runs, with no Escape. The
        // close cancels the turn, and the turn's end stops the commands.
        const closedAt = Date.now();
        await session.sendText("/close");
        const doneLine = /^(\d+) \[shell\] steering-detached command stops done turn_id=\d+ count=4/m;
        await waitForCondition(() => doneLine.test(readFileSync(tracePath, "utf8")), "stops done after the close", TIMEOUT);
        const stopsMs = Number(doneLine.exec(readFileSync(tracePath, "utf8"))![1]) - closedAt;
        await waitForCondition(() => !pids.some(isProcessAlive), "stubborn commands end after the close", TIMEOUT);
        expect(session.isAlive()).toBe(true);
        // The four stops waited together: one at a time they take about
        // 2.85 s each, over 11 s, and together about 2 s plus 0.8 s for each
        // close, under 6 s.
        expect(stopsMs).toBeLessThan(9_000);
        const trace = readFileSync(tracePath, "utf8");
        const ended = new Set([...trace.matchAll(
          /\[shell\] stopped steering-detached command session_id=(\S+) force=\S+ ended=true/g,
        )].map((match) => match[1]));
        expect(ended.size).toBe(4);
        expect(trace).not.toContain("steering-detached command stop failed");

        await session.waitForComposer(TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        for (const pid of pids) if (isProcessAlive(pid)) process.kill(pid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "Escape keeps a command the model started in the background",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-background-escape-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const backgroundPidPath = join(workspace, "background-tool.pid");
      const steeredPidPath = join(workspace, "steered-tool.pid");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const steering = "Check the config while those commands run.";
      const pidCommand = (path: string) => `printf %s $$ > ${JSON.stringify(path)}; exec sleep 90`;
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        // The model leaves this one in the background itself.
        fakeGatewayToolCall("background_escape_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 0,
            timeout_ms: 600_000,
            command: pidCommand(backgroundPidPath),
          },
        }),
        fakeGatewayToolCall("steered_escape_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            command: pidCommand(steeredPidPath),
          },
        }),
        () => heldGatewayResponse(hold),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-background-escape-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell",
        },
      });

      const pids: number[] = [];
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the background escape fixture.");
        await waitForCondition(
          () => existsSync(steeredPidPath) && readTrimmed(steeredPidPath) !== "" &&
            existsSync(backgroundPidPath) && readTrimmed(backgroundPidPath) !== "",
          "both command pids",
        );
        const backgroundPid = Number(readTrimmed(backgroundPidPath));
        const steeredPid = Number(readTrimmed(steeredPidPath));
        pids.push(backgroundPid, steeredPid);
        expect(isProcessAlive(backgroundPid)).toBe(true);
        expect(isProcessAlive(steeredPid)).toBe(true);
        await session.sendText(steering);
        await waitForCondition(
          () => steeringGateway.requests.length === 3 && hold.started,
          "steering request while the commands run",
        );
        expect(steeringGateway.requests[2]!.body).toContain("steering_notice");

        await session.sendInterruptEscapePair(TIMEOUT);
        await waitForCondition(() => hold.cancelled, "held steering request cancellation");
        await waitForCondition(
          () => !isProcessAlive(steeredPid),
          "steering-detached command exit after Escape",
        );
        await waitForCondition(
          () => readFileSync(tracePath, "utf8").includes("outcome_kind=interrupted"),
          "interrupted turn outcome",
        );
        // Only the steered command was stopped.
        const trace = readFileSync(tracePath, "utf8");
        expect(trace.match(/stopping steering-detached command /g) ?? []).toHaveLength(1);
        expect(isProcessAlive(backgroundPid)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(session.isAlive()).toBe(true);
        expect(session.isPaneAlive()).toBe(true);
      } finally {
        for (const pid of pids) if (isProcessAlive(pid)) process.kill(pid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "Escape keeps a background command the model was polling when steering came",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-polled-escape-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const backgroundPidPath = join(workspace, "polled-tool.pid");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const steering = "Check the config while that server runs.";
      const hold: HoldState = { started: false, cancelled: false };
      const steeringGateway = startFakeGateway([
        // The model starts a server in the background itself, then waits on
        // its output, and steering cuts that wait short.
        fakeGatewayToolCall("polled_start_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 0,
            timeout_ms: 600_000,
            command: `printf %s $$ > ${JSON.stringify(backgroundPidPath)}; exec sleep 90`,
          },
        }),
        fakeGatewayToolCall("polled_wait_tool", "shell", {
          request: { action: "interact", session_id: "shell-1", yield_time_ms: 30_000 },
        }),
        () => heldGatewayResponse(hold),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-polled-escape-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,shell",
        },
      });

      let backgroundPid = 0;
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Start the server and watch it.");
        await waitForCondition(
          () => existsSync(backgroundPidPath) && readTrimmed(backgroundPidPath) !== "",
          "background command pid",
        );
        backgroundPid = Number(readTrimmed(backgroundPidPath));
        await waitForCondition(
          () => /execution_start[^\n]*call_id=polled_wait_tool/.test(readFileSync(tracePath, "utf8")),
          "interact poll start",
        );
        await session.sendText(steering);
        await waitForCondition(
          () => steeringGateway.requests.length === 3 && hold.started,
          "steering request while the poll waits",
        );
        // Steering cut the poll short, so its result carries the notice.
        expect(steeringGateway.requests[2]!.body).toContain("steering_notice");
        await waitForCondition(() => isProcessAlive(backgroundPid), "background command alive before Escape");

        await session.sendInterruptEscapePair(TIMEOUT);
        await waitForCondition(() => hold.cancelled, "held steering request cancellation");
        // The stops of steering-detached commands, which run after the turn
        // is reported, found nothing to stop.
        await waitForCondition(
          () => /steering-detached command stops done turn_id=\d+ count=0/.test(readFileSync(tracePath, "utf8")),
          "steering-detached stops done",
        );
        await waitForCondition(
          () => isProcessAlive(backgroundPid) &&
            !readFileSync(tracePath, "utf8").includes("stopping steering-detached command"),
          "background command kept after Escape",
        );
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(session.isAlive()).toBe(true);
        expect(session.isPaneAlive()).toBe(true);
      } finally {
        if (backgroundPid > 0 && isProcessAlive(backgroundPid)) process.kill(backgroundPid, "SIGKILL");
      }
    },
    TIMEOUT * 2,
  );

  for (const tty of [false, true]) test(
    `Escape interrupts a running tool and starts pending steering without review with tty=${tty}`,
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-immediate-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPath = join(workspace, "immediate-steering-tool.pid");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const steering = "Apply IMMEDIATE_STEERING_SENTINEL now.";
      const finalText = "IMMEDIATE_STEERING_COMPLETE";
      // The shell becomes `sleep`, so the pid it writes is the command's own.
      const command = `printf %s $$ > ${JSON.stringify(pidPath)}; exec sleep 90`;
      const steeringGateway = startFakeGateway([
        fakeGatewayToolCall("immediate_steering_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            tty,
            command,
          },
        }),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-immediate-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt,history",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the immediate steering fixture.");
      await session.waitForText("Running printf", TIMEOUT);
      await waitForCondition(
        () => existsSync(pidPath) && readTrimmed(pidPath) !== "",
        "immediate steering command pid",
      );
      const commandPid = Number(readTrimmed(pidPath));
      expect(isProcessAlive(commandPid)).toBe(true);
      await session.sendText(steering);
      await session.waitForText(`┋ ${steering}`, TIMEOUT);
      expect(steeringGateway.requests).toHaveLength(1);

      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () => steeringGateway.requests.length === 2,
        "immediate steering request",
      );

      const continuedBody = steeringGateway.requests[1]!.body;
      const trace = readFileSync(tracePath, "utf8");
      expect(continuedBody).toContain("Run the immediate steering fixture.");
      expect(continuedBody).toContain(steering);
      expect(trace).toContain("steering_pending=true");
      expect(trace).toContain("outcome_kind=interrupted");
      // The interrupt ends the command, so no process outlives its session.
      await waitForCondition(
        () => !isProcessAlive(commandPid),
        "interrupted command exit",
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "Escape ends a running tty command with no steering",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-tty-escape-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const pidPath = join(workspace, "tty-escape-tool.pid");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // The shell becomes `sleep`, so the pid it writes is the command's own.
      const command = `printf %s $$ > ${JSON.stringify(pidPath)}; exec sleep 90`;
      const escapeGateway = startFakeGateway([
        fakeGatewayToolCall("tty_escape_tool", "shell", {
          request: {
            action: "run",
            yield_time_ms: 30_000,
            timeout_ms: 600_000,
            tty: true,
            command,
          },
        }),
      ]);
      gateway = escapeGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-tty-escape-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: escapeGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: escapeGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: escapeGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,worker,input,tool,interrupt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the tty escape fixture.");
      await session.waitForText("Running printf", TIMEOUT);
      await waitForCondition(
        () => existsSync(pidPath) && readTrimmed(pidPath) !== "",
        "tty escape command pid",
      );
      const commandPid = Number(readTrimmed(pidPath));
      expect(isProcessAlive(commandPid)).toBe(true);

      await session.sendInterruptEscapePair(TIMEOUT);
      // The interrupt ends the command, so no process outlives its session.
      await waitForCondition(
        () => !isProcessAlive(commandPid),
        "interrupted tty command exit",
      );
      // fx can write the interrupt outcome after the command exits.
      await waitForCondition(
        () => readFileSync(tracePath, "utf8").includes("outcome_kind=interrupted"),
        "interrupted turn outcome",
      );
      expect(escapeGateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "rich steering interrupts tool-free generation without queue UI",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-queued-order-")));
      const home = join(root, "home");
      const launchAncestor = join(home, "projects");
      const workspacePath = join(launchAncestor, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspace = realpathSync(workspacePath);
      const nested = join(workspace, "assets", "nested");
      const sibling = join(workspace, "sibling");
      mkdirSync(nested, { recursive: true });
      mkdirSync(sibling, { recursive: true });
      const imagePath = join(nested, "steering-snapshot.png");
      copyFileSync(
        join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"),
        imagePath,
      );
      const image = realpathSync(imagePath);
      const expectedImageData = readFileSync(image).toString("base64");
      const oldGlobalRule = "STEERING_SNAPSHOT_OLD_GLOBAL_RULE";
      const oldAncestorRule = "STEERING_SNAPSHOT_OLD_ANCESTOR_RULE";
      const oldRootRule = "STEERING_SNAPSHOT_OLD_ROOT_RULE";
      const oldNestedRule = "STEERING_SNAPSHOT_OLD_NESTED_RULE";
      const oldSiblingRule = "STEERING_SNAPSHOT_OLD_SIBLING_MUST_BE_ABSENT";
      const newGlobalRule = "STEERING_SNAPSHOT_NEW_GLOBAL_MUST_BE_ABSENT";
      const newAncestorRule = "STEERING_SNAPSHOT_NEW_ANCESTOR_MUST_BE_ABSENT";
      const newRootRule = "STEERING_SNAPSHOT_NEW_ROOT_MUST_BE_ABSENT";
      const newNestedRule = "STEERING_SNAPSHOT_NEW_NESTED_MUST_BE_ABSENT";
      const newSiblingRule = "STEERING_SNAPSHOT_NEW_SIBLING_MUST_BE_ABSENT";
      writeFileSync(join(home, ".fx", "AGENTS.md"), `${oldGlobalRule}\n`);
      writeFileSync(join(launchAncestor, "AGENTS.md"), `${oldAncestorRule}\n`);
      writeFileSync(join(workspace, "AGENTS.md"), `${oldRootRule}\n`);
      writeFileSync(join(nested, "AGENTS.md"), `${oldNestedRule}\n`);
      writeFileSync(join(sibling, "AGENTS.md"), `${oldSiblingRule}\n`);
      const hold: HoldState = { started: false, cancelled: false };
      const activeBefore = "ACTIVE_ASSISTANT_BEFORE_STEERING_SENTINEL\n";
      const activeAfter = "ACTIVE_ASSISTANT_AFTER_STEERING_MUST_BE_ABSENT\n";
      const steeringPrompt = "RICH_STEERING_CANONICAL_ORDER_SENTINEL";
      const steeringDone = "RICH_STEERING_CANONICAL_ORDER_DONE";
      const steeringGateway = startFakeGateway(
        [
          () => splitHeldTextResponse(hold, activeBefore, activeAfter),
          fakeGatewayFinalText(steeringDone),
        ],
        {
          models: [{
            id: MODEL,
            type: "language",
            tags: ["vision", "file-input", "tool-use"],
          }],
        },
      );
      gateway = steeringGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        minimumHistoryLines: 2_000,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-rich-steering-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: steeringGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: steeringGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${steeringGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,gateway,stream,worker,input,prompt,context",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Hold the active turn open.");
      await waitForCondition(
        () => steeringGateway.requests.length === 1 && hold.started,
        "held active Gateway request",
      );
      await session.waitForText("Generating", TIMEOUT);

      await session.sendText(`/image ${image}`);
      await session.waitForText("attached image: steering-snapshot.png", TIMEOUT);
      await session.sendText(steeringPrompt);

      const traced = (matches: (line: string) => boolean) =>
        existsSync(tracePath) && readFileSync(tracePath, "utf8").split("\n").some(matches);
      // The steering's turn reads the rules once, when it starts after the
      // held turn ends: the image folder's rules (D93) and then the check of
      // every rule file the model holds. A rewrite from then on must not
      // reach the steering request.
      await waitForCondition(
        () => traced((line) => line.includes("[prompt] enqueue bytes=") && line.includes("stream_active=true") && !line.includes(steeringPrompt)),
        "the steering's submission",
      );
      await waitForCondition(
        () => traced((line) => line.includes("[context] attached folder rules images=1 ")),
        "the steering turn's image folder rules",
      );
      await waitForCondition(
        () => readFileSync(tracePath, "utf8").split("\n").filter((line) => line.includes("[context] rule updates checked ")).length >= 2,
        "the steering turn's rule check",
      );
      writeFileSync(join(home, ".fx", "AGENTS.md"), `${newGlobalRule}\n`);
      writeFileSync(join(launchAncestor, "AGENTS.md"), `${newAncestorRule}\n`);
      writeFileSync(join(workspace, "AGENTS.md"), `${newRootRule}\n`);
      writeFileSync(join(nested, "AGENTS.md"), `${newNestedRule}\n`);
      writeFileSync(join(sibling, "AGENTS.md"), `${newSiblingRule}\n`);

      await waitForCondition(() => hold.cancelled, "rich steering cancellation");
      await session.waitForText(steeringDone, TIMEOUT);
      await waitForCondition(
        () => steeringGateway.requests.length === 2,
        "rich steering request",
      );

      const steeringBody = steeringGateway.requests[1]!.body;
      const steeringRequest = JSON.parse(steeringBody) as {
        prompt: Array<{ role?: string; content?: unknown }>;
      };
      const steeringUser = steeringRequest.prompt.filter((message) =>
        message.role === "user"
      ).at(-1);
      expect(steeringUser).toBeDefined();
      expect(Array.isArray(steeringUser!.content)).toBe(true);
      const steeringParts = steeringUser!.content as Array<Record<string, unknown>>;
      expect(steeringParts.filter((part) => part.type === "file")).toEqual([{
        type: "file",
        mediaType: "image/png",
        data: { type: "data", data: expectedImageData },
      }]);
      expect(steeringBody).toContain("<user_steering>");
      expect(steeringBody).not.toContain("<turn_aborted>");
      expect(steeringBody).not.toContain(
        "The previous response ended before completion.",
      );
      expect(countOccurrences(steeringBody, oldGlobalRule)).toBe(1);
      expect(countOccurrences(steeringBody, oldAncestorRule)).toBe(1);
      expect(countOccurrences(steeringBody, oldRootRule)).toBe(1);
      expect(countOccurrences(steeringBody, oldNestedRule)).toBe(1);
      expect(steeringBody.indexOf(oldGlobalRule)).toBeLessThan(
        steeringBody.indexOf(oldAncestorRule),
      );
      expect(steeringBody.indexOf(oldAncestorRule)).toBeLessThan(
        steeringBody.indexOf(oldRootRule),
      );
      expect(steeringBody.indexOf(oldRootRule)).toBeLessThan(
        steeringBody.indexOf(oldNestedRule),
      );
      expect(steeringBody).not.toContain(oldSiblingRule);
      expect(steeringBody).not.toContain(newGlobalRule);
      expect(steeringBody).not.toContain(newAncestorRule);
      expect(steeringBody).not.toContain(newRootRule);
      expect(steeringBody).not.toContain(newNestedRule);
      expect(steeringBody).not.toContain(newSiblingRule);

      const finalScrollback = await session.captureFullScrollbackEscapes();
      const steeringPromptIndex = finalScrollback.indexOf(steeringPrompt);
      const steeringDoneIndex = finalScrollback.indexOf(steeringDone);
      expect(finalScrollback).not.toContain(activeBefore.trim());
      expect(finalScrollback).not.toContain(activeAfter.trim());
      expect(steeringPromptIndex).toBeGreaterThanOrEqual(0);
      expect(steeringDoneIndex).toBeGreaterThan(steeringPromptIndex);
      expect(countOccurrences(finalScrollback, steeringPrompt)).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "an edited rule file reaches the next turn as its changed lines while the instructions keep their bytes",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-rule-updates-")));
      const home = join(root, "home");
      const workspace = join(home, "work");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(join(workspace, "sub"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const rootRules = ["# Rules", "Use tabs.", "Test first.", "Keep functions small.", "Name things for what they are.", "Return early on errors."].join("\n") + "\n";
      const subRules = ["# Sub rules", "Use spaces.", "Prefer small modules.", "Document every export.", "Keep tests beside the code."].join("\n") + "\n";
      writeFileSync(join(workspace, "AGENTS.md"), rootRules);
      writeFileSync(join(workspace, "sub", "AGENTS.md"), subRules);
      writeFileSync(join(workspace, "sub", "seed.txt"), "seed\n");
      const rootEdit = "RULE_UPDATE_ROOT_EDIT: answer in French.";
      const subEdit = "RULE_UPDATE_SUB_EDIT: use snake_case.";
      const rootEditWhileClosed = "RULE_UPDATE_ROOT_EDIT_WHILE_CLOSED";
      type Message = { role: string; content: unknown };
      const promptOf = (body: string) => (JSON.parse(body) as { prompt: Message[] }).prompt;
      const ruleGateway = startDynamicFakeGateway((body) => {
        const prompt = promptOf(body);
        const turns = prompt.filter((message) => message.role === "user").length;
        if (turns === 1 && prompt.at(-1)!.role !== "tool") {
          return fakeGatewayToolCall("rule_update_seed", "read_file", { path: "sub/seed.txt" });
        }
        return fakeGatewayFinalText(`RULE_UPDATE_DONE_${turns}`);
      });
      gateway = ruleGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-rule-update-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: ruleGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: ruleGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: ruleGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${ruleGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: MODEL,
      };
      const stderrPath = join(root, "stderr.log");
      session = await TmuxSession.create({ cwd: workspace, stderrPath, width: 120, height: 40, env });
      await session.waitForComposer(TIMEOUT);
      const turn = async (text: string, done: string) => {
        await session!.sendText(text);
        await session!.waitForReplyAndTurnEnd(done, TIMEOUT);
      };
      await turn("Read the seed.", "RULE_UPDATE_DONE_1");
      writeFileSync(join(workspace, "AGENTS.md"), `${rootRules}${rootEdit}\n`);
      writeFileSync(join(workspace, "sub", "AGENTS.md"), `${subRules}${subEdit}\n`);
      await turn("Go on.", "RULE_UPDATE_DONE_2");
      await turn("Go on again.", "RULE_UPDATE_DONE_3");

      const prompts = ruleGateway.requests.map((request) => promptOf(request.body));
      expect(prompts).toHaveLength(4);
      const instructions = (prompt: Message[]) => JSON.stringify(prompt.filter((message) => message.role === "system"));
      const lastUser = (prompt: Message[]) => JSON.stringify(prompt.filter((message) => message.role === "user").at(-1));
      // The instructions keep the bytes the provider cached (PromptCache.tla
      // MidSessionKeepsHistory); the edits ride on the next turn's message.
      expect(instructions(prompts[2]!)).toBe(instructions(prompts[0]!));
      expect(instructions(prompts[3]!)).toBe(instructions(prompts[0]!));
      const updated = lastUser(prompts[2]!);
      expect(updated).toContain(`<project-rules-update from=\\"AGENTS.md\\">`);
      expect(updated).toContain(`+${rootEdit}`);
      expect(updated).toContain(`<project-rules-update from=\\"sub/AGENTS.md\\">`);
      expect(updated).toContain(`+${subEdit}`);
      expect(updated).not.toContain("Use tabs.");
      expect(lastUser(prompts[3]!)).not.toContain("project-rules");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      // A new process sends the instructions the session saved, so the
      // provider's cached prefix stays (PromptCache.tla closed_edit). A file
      // that changed while fx was closed rides on the turn's message, whole,
      // since fx kept only its stamp from the earlier note.
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      writeFileSync(join(workspace, "AGENTS.md"), `${rootRules}${rootEdit}\n${rootEditWhileClosed}\n`);
      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        stderrPath: resumedStderr,
        width: 120,
        height: 40,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await turn("Go on after the resume.", "RULE_UPDATE_DONE_4");
      const resumed = promptOf(ruleGateway.requests[4]!.body);
      expect(instructions(resumed)).toBe(instructions(prompts[0]!));
      expect(instructions(resumed)).not.toContain(rootEditWhileClosed);
      const resumedTurn = lastUser(resumed);
      expect(resumedTurn).toContain(`<project-rules from=\\"AGENTS.md\\">`);
      expect(resumedTurn).toContain("The rules below replace the earlier copy from the same file.");
      expect(resumedTurn).toContain(rootEditWhileClosed);
      expect(resumedTurn).not.toContain("sub/AGENTS.md");
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "active /permissions preserves a held post-tool turn and next prompt",
    async () => {
      const artifacts = createArtifactRoot();
      const home = join(artifacts, "home");
      const workspacePath = join(artifacts, "workspace");
      const stderrPath = join(artifacts, "stderr.log");
      const readFilename = "ACTIVE_PERMISSION_READ_SENTINEL.txt";
      // The group's only call is its header.
      const toolHeader = `● Read ${readFilename}`;
      const activeBefore = "ACTIVE_PERMISSION_BEFORE_SENTINEL\n";
      const activeAfter = "ACTIVE_PERMISSION_AFTER_SENTINEL\n";
      const followupPrompt = "ACTIVE_PERMISSION_FOLLOWUP_PROMPT_SENTINEL";
      const followupResponse = "ACTIVE_PERMISSION_FOLLOWUP_RESPONSE_SENTINEL";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspacePath, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(join(workspacePath, readFilename), "active permission fixture\n");
      const workspace = realpathSync(workspacePath);
      const hold: HoldState = { started: false, cancelled: false };
      const heldGateway = startFakeGateway([
        fakeGatewayToolCall(
          "active_permission_read",
          "read_file",
          { path: readFilename },
        ),
        () => splitHeldTextResponse(hold, activeBefore, activeAfter),
        fakeGatewayFinalText(followupResponse),
      ]);
      gateway = heldGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-active-permission-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: heldGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Exercise the active permissions fixture.");
      await waitForCondition(
        () => heldGateway.requests.length === 2 && hold.started,
        "held post-tool continuation",
      );

      // The panel opens in the footer while the held turn keeps running above it.
      await session.sendText("/permissions");
      await waitForPanel(session, "Permissions", TIMEOUT, (panel) => panel.fields.Mode === "auto");
      await waitForEscapedScrollback(
        session,
        (candidate) => {
          const visible = normalizedPaneText(candidate);
          return heldGateway.requests.length === 2 &&
            hold.started &&
            visible.includes(toolHeader) &&
            visible.includes("Generating");
        },
        "the permissions panel during held post-tool continuation",
      );
      await closePanel(session, "Permissions", TIMEOUT);
      expect(heldGateway.requests).toHaveLength(2);
      expect(hold.cancelled).toBe(false);

      hold.release?.();
      await session.waitForPane(
        (pane) =>
          pane.includes(activeBefore.trim()) &&
          pane.includes(activeAfter.trim()) &&
          turnSettled(pane),
        TIMEOUT,
      );
      expect(heldGateway.requests).toHaveLength(2);

      await session.sendText(followupPrompt);
      await waitForCondition(
        () => heldGateway.requests.length === 3,
        "follow-up Gateway request",
      );
      await session.waitForText(followupResponse, TIMEOUT);
      await session.waitForPane(
        (pane) => pane.includes(followupResponse) && turnSettled(pane),
        TIMEOUT,
      );

      const followupRequest = JSON.parse(heldGateway.requests[2]!.body) as {
        prompt: Array<{ role: string; content: unknown }>;
      };
      const followupContext = JSON.stringify(followupRequest.prompt);
      expect(followupContext).toContain(readFilename);
      expect(followupContext).toContain(activeBefore.trim());
      expect(followupContext).toContain(activeAfter.trim());
      expect(followupContext).toContain(followupPrompt);
      expect(heldGateway.requests).toHaveLength(3);
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "second Ctrl+C exits after active stream cancellation",
    async () => {
      const artifacts = createArtifactRoot();
      const home = join(artifacts, "home");
      const workspace = join(artifacts, "workspace");
      const stderrPath = join(artifacts, "stderr.log");
      const tracePath = join(artifacts, "trace.log");
      const tapePath = join(artifacts, "session.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const hold: HoldState = { started: false, cancelled: false };
      const heldGateway = startFakeGateway([
        () => heldGatewayResponse(hold),
      ]);
      gateway = heldGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        remainOnExit: true,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-active-ctrlc-exit-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: heldGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: heldGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "gateway,app,input,interrupt,worker,sse",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(
        "Write a slow long response in 120 numbered short lines. Start immediately and do not use tools.",
      );
      await waitForCondition(
        () => heldGateway.requests.length === 1 && hold.started,
        "held active stream",
      );
      await session.waitForText("Working", TIMEOUT);

      await session.sendKeys("C-c");
      // The question shows on the row while it still reads "▪ Cancelling…",
      // before the cancel is kept, so the wait is for the kept row too.
      const afterFirst = await session.waitForAllText([
        "What can fx do differently?",
        "▪ Cancelled",
      ], TIMEOUT);
      await waitForCondition(() => hold.cancelled, "stream cancellation");
      expect(afterFirst).toContain("▪ Cancelled");
      expect(afterFirst).not.toContain("⊘ Cancelled");
      expect(afterFirst).not.toContain("Cancelling");
      expect(session.isPaneAlive()).toBe(true);

      const scrollbackAfterFirst = await session.captureFullScrollbackEscapes();
      expect(
        countOccurrences(scrollbackAfterFirst, "What can fx do differently?"),
      ).toBe(1);

      await session.sendKeys("C-c");
      await waitForCondition(
        () => !session!.isPaneAlive(),
        "pane exit after second Ctrl+C",
        3_000,
      );

      const scrollback = await session.captureFullScrollback();
      const trace = readFileSync(tracePath, "utf8");
      expect(scrollback).toContain("What can fx do differently?");
      expect(
        countOccurrences(scrollback, "What can fx do differently?"),
      ).toBe(1);
      expect(scrollback).not.toContain("⊘ Cancelled");
      expect(scrollback).not.toContain("Cancelling");
      expect(countOccurrences(trace, "source=input_active_stream")).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(
        execFxSync(["replay", tapePath, "--json"], {
          encoding: "utf8",
        }),
      ).not.toBe("");
    },
    TIMEOUT,
  );

  test(
    "Ctrl+C exit hint disarms for history recall, bare Escape, and idle expiry",
    async () => {
      const artifacts = createArtifactRoot();
      const home = join(artifacts, "home");
      const workspace = join(artifacts, "workspace");
      const stderrPath = join(artifacts, "stderr.log");
      const tracePath = join(artifacts, "trace.log");
      const tapePath = join(artifacts, "session.fxtape");
      const prompt = "Recall CTRL_C_EXIT_HISTORY_SENTINEL exactly.";
      const finalText = "CTRL_C_EXIT_HISTORY_DONE";
      const exitHint = "press ctrl+c again to exit";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        '{"prompt_history":{"enabled":true}}',
      );

      const fakeGateway = startFakeGateway([
        fakeGatewayFinalText(finalText),
      ]);
      gateway = fakeGateway;
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        remainOnExit: true,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-ctrl-c-history-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: fakeGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: fakeGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: fakeGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,gateway,stream,worker,input,prompt",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText(prompt);
      await session.waitForText(finalText, TIMEOUT);
      await waitForCondition(
        () =>
          existsSync(tracePath) &&
          readFileSync(tracePath, "utf8").includes("event=stream_complete"),
        "completed prompt before Ctrl+C history recall",
      );

      await session.sendKeys("C-c");
      await session.waitForText(exitHint, TIMEOUT);
      await session.sendKeys("Up");
      const recalledPane = await session.waitForPane(
        (pane) => countOccurrences(pane, prompt) >= 2 && !pane.includes(exitHint),
        TIMEOUT,
      );
      expect(countOccurrences(recalledPane, prompt)).toBeGreaterThanOrEqual(2);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      const rearmedPane = await session.waitForPane(
        (pane) =>
          countOccurrences(pane, prompt) === 1 &&
          pane.split("\n").some(isEmptyComposerLine) &&
          pane.includes(exitHint),
        TIMEOUT,
      );
      expect(rearmedPane).toContain(exitHint);
      expect(session.isPaneAlive()).toBe(true);

      await session.waitForPane(
        (pane) => !pane.includes(exitHint),
        5_000,
      );
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      await session.waitForText(exitHint, TIMEOUT);
      expect(session.isPaneAlive()).toBe(true);

      const semanticDisarm =
        "event=ctrl_c_exit_disarmed reason=semantic_action";
      const semanticDisarmsBeforeEscape = countOccurrences(
        readFileSync(tracePath, "utf8"),
        semanticDisarm,
      );
      await session.sendKeys("Escape");
      await waitForCondition(
        () =>
          countOccurrences(
            readFileSync(tracePath, "utf8"),
            semanticDisarm,
          ) === semanticDisarmsBeforeEscape + 1,
        "bare Escape semantic disarm",
        1_000,
      );
      await session.waitForPane((pane) => !pane.includes(exitHint), 1_000);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-c");
      await session.waitForText(exitHint, TIMEOUT);
      expect(session.isPaneAlive()).toBe(true);

      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain(semanticDisarm);
      expect(trace).toContain("event=ctrl_c_exit_disarmed reason=timeout");

      await session.sendKeys("C-c");
      await waitForCondition(
        () => !session!.isPaneAlive(),
        "pane exit after valid second Ctrl+C",
        3_000,
      );

      expect(fakeGateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(tapePath)).toBe(true);
      expect(
        execFxSync(["replay", tapePath, "--json"], {
          encoding: "utf8",
        }),
      ).not.toBe("");
    },
    TIMEOUT,
  );

  test(
    "canonical interleaved tool streams preserve ordering and lifecycle identity",
    async () => {
      const stage = lifecycleStage();
      const observed = await runCanonicalLifecycleFixture(stage);
      const normalizedPane = normalizedPaneText(observed.pane);

      expect(observed.fixtureSha256).toBe(CANONICAL_A_B_SHA256);
      expect(observed.wrapperAliveAtCapture).toBe(true);
      expect(observed.childAliveAtCapture).toBe(false);
      expect(observed.wrapperStatus).toBe(0);
      expect(terminalModeWithoutPendin(observed.sttyAfter)).toBe(
        terminalModeWithoutPendin(observed.sttyBefore),
      );

      if (stage === "baseline-silent" || stage === "fatal-reported") {
        expect(observed.childStatus).toBe(1);
        expect(observed.requestCount).toBe(1);
        expect(countTraceEvent(observed.trace, "before_tool_execution")).toBe(0);
        expect(observed.trace).toContain("LifecycleReconciliationCollision");
        expect(observed.pane).toContain("● Reading");
        expect(observed.pane).toContain(`Searching ${CANONICAL_GREP_PATTERN}`);
        expect(normalizedPane).not.toContain(CANONICAL_PRE_TOOL_TEXT);
        expect(observed.stderr).toBe(
          stage === "baseline-silent"
            ? ""
            : "fx: lifecycle reconciliation collision\n",
        );
        return;
      }

      expect(observed.reachedFinal).toBe(true);
      expect(observed.helpVisible).toBe(true);
      expect(observed.childStatus).toBe(0);
      expect(observed.requestCount).toBe(2);
      expect(observed.requestCountAfterHelp).toBe(2);
      expect(observed.stderr).toBe("");
      expect(observed.trace).not.toContain("LifecycleReconciliationCollision");
      if (stage === "corrected") {
        expect(
          countOccurrences(normalizedPane, CANONICAL_PRE_TOOL_TEXT),
        ).toBe(1);
        expect(normalizedPane.indexOf(CANONICAL_PRE_TOOL_TEXT)).toBeLessThan(
          normalizedPane.indexOf(CANONICAL_READ_PATH),
        );
        expect(normalizedPane.indexOf(CANONICAL_PRE_TOOL_TEXT)).toBeLessThan(
          normalizedPane.indexOf(CANONICAL_GREP_PATTERN),
        );
      }
      expect(
        countOccurrences(normalizedPane, `├ Read ${CANONICAL_READ_PATH}`),
      ).toBe(1);
      expect(
        countOccurrences(
          normalizedPane,
          `└ Searched ${CANONICAL_GREP_PATTERN}`,
        ),
      ).toBe(1);
      expect(countOccurrences(normalizedPane, CANONICAL_FINAL_TEXT)).toBe(1);

      const resultIds = collectToolResultIds(observed.parsedRequests[1]).sort();
      expect(resultIds).toEqual(["grep_b", "read_a"]);
      expect(
        collectTypedToolResults(observed.parsedRequests[1]).sort((a, b) =>
          a.toolCallId.localeCompare(b.toolCallId)
        ),
      ).toEqual([
        {
          toolCallId: "grep_b",
          toolName: "grep_files",
          outputType: "text",
        },
        {
          toolCallId: "read_a",
          toolName: "read_file",
          outputType: "text",
        },
      ]);
      expect(countTraceEvent(observed.trace, "before_tool_execution", "read_a"))
        .toBe(1);
      expect(countTraceEvent(observed.trace, "before_tool_execution", "grep_b"))
        .toBe(1);
      for (
        const sentinel of [
          "FX_MODEL_TEXT_SENTINEL",
          "FX_FINAL_RESPONSE_SENTINEL",
          "FX_PATH_SENTINEL",
          "FX_PATTERN_SENTINEL",
        ]
      ) {
        expect(observed.trace).not.toContain(sentinel);
      }
    },
    60_000,
  );

  test(
    "parallel read lifecycle updates preserve current grouped scrollback",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-status-scrollback-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const pre_tool_lines = Array.from(
        { length: 10 },
        (_, index) => `SCROLL_PRE_${String(index + 1).padStart(2, "0")}`,
      );
      const final_text = "SCROLLBACK_FINAL_SENTINEL";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({}),
      );
      writeFileSync(join(workspace, "one.txt"), "first fixture\n");
      writeFileSync(join(workspace, "two.txt"), "second fixture\n");

      const readBatch = createHeldSseStream();
      for (const event of [
        { type: "text-start", id: "scrollback_text" },
        {
          type: "text-delta",
          id: "scrollback_text",
          delta: `${pre_tool_lines.slice(0, 5).join("\n")}\n`,
        },
        {
          type: "text-delta",
          id: "scrollback_text",
          delta: `${pre_tool_lines.slice(5).join("\n")}\n`,
        },
        { type: "text-end", id: "scrollback_text" },
        {
          type: "tool-call",
          toolCallId: "scrollback_read_one",
          toolName: "read_file",
          input: { path: "one.txt" },
        },
        {
          type: "tool-call",
          toolCallId: "scrollback_read_two",
          toolName: "read_file",
          input: { path: "two.txt" },
        },
      ]) readBatch.sendRaw(sseData(event));
      const scrollback_gateway = startFakeGateway([
        readBatch.response,
        fakeGatewayFinalText(final_text),
      ]);
      gateway = scrollback_gateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-status-scrollback-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: scrollback_gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: scrollback_gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: scrollback_gateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({
        cwd: workspace,
        width: 64,
        height: 16,
        minimumHistoryLines: 200,
        stderrPath,
        env,
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read both fixtures.");
      try {
        await session.waitForText("Preparing to read one.txt, two.txt", TIMEOUT);
        readBatch.sendRaw(sseData({
          type: "finish",
          finishReason: { unified: "tool-calls", raw: "tool-calls" },
        }) + sseData("[DONE]"));
      } finally {
        readBatch.close();
      }
      await session.waitForReplyAndTurnEnd(final_text, TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      let previous_index = -1;
      for (const line of pre_tool_lines) {
        expect(countOccurrences(scrollback, line)).toBe(1);
        const line_index = scrollback.indexOf(line);
        expect(line_index).toBeGreaterThan(previous_index);
        previous_index = line_index;
      }
      // Live and resumed share the same compact read row; Ctrl+O keeps each call.
      expect(scrollback).toContain("● Read one.txt, two.txt");
      expect(scrollback).not.toContain("Preparing to read");
      expect(scrollback).not.toContain("Pending read");
      await session.sendKeys("C-o");
      const full = await session.waitForAllText(["esc close · pgup/pgdn scroll", "● Read one.txt", "● Read two.txt"], TIMEOUT);
      expect(full).toContain("● Read one.txt");
      expect(full).toContain("● Read two.txt");
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        width: 64,
        height: 16,
        minimumHistoryLines: 200,
        stderrPath: resumedStderr,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await session.waitForText(final_text, TIMEOUT);
      const resumed = await session.captureFullScrollback();
      expect(resumed).toContain("● Read one.txt, two.txt");
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "parallel saved-output reads name the command they read",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-parallel-saved-reads-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // Large enough that fx saves the command output behind a handle.
      const lines = Array.from({ length: 4000 }, (_, index) => `SAVED_LINE_${String(index).padStart(5, "0")}`);
      lines[2500] = "PARALLEL_READ_MATCH";
      writeFileSync(join(workspace, "source.txt"), `${lines.join("\n")}\n`);

      const readGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as {
          prompt: Array<{ role: string; content: unknown }>;
        };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        ) as Array<Record<string, unknown>>;
        const output = (callId: string): string | null => {
          const part = parts.find((candidate) =>
            candidate.type === "tool-result" && candidate.toolCallId === callId,
          );
          return part ? contentText(part.output) : null;
        };
        if (output("parallel_read_query") !== null && output("parallel_read_range") !== null) {
          return fakeGatewayFinalText("PARALLEL_READS_FINISHED");
        }
        const source = output("parallel_read_source");
        if (source === null) {
          return fakeGatewayToolCall("parallel_read_source", "shell", {
            request: { action: "run", command: "cat source.txt", profile: "clean", yield_time_ms: 30000 },
          });
        }
        const handle = parseShellResult(source).full_output_handle ?? null;
        if (!handle) return new Response("missing saved output handle", { status: 500 });
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "parallel_read_query",
            toolName: "read_tool_result",
            input: { request: { handle, query: "PARALLEL_READ_MATCH" } },
          },
          {
            type: "tool-call",
            toolCallId: "parallel_read_range",
            toolName: "read_tool_result",
            input: { request: { handle, start_byte: 20000, byte_count: 1024 } },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]);
      }, { classifierDecision: "clear" });
      gateway = readGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 110,
        height: 35,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-parallel-saved-reads-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_SOUND: "0",
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: readGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: readGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: readGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "tool",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the fixture, then search and page its saved output.");
      await session.waitForReplyAndTurnEnd("PARALLEL_READS_FINISHED", TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      // Both reads ran as one parallel group and still name their source.
      expect(readFileSync(tracePath, "utf8")).toMatch(/parallel_tool_group_start[^\n]*count=2/);
      expect(scrollback).toContain("Searched cat source.txt output for \"PARALLEL_READ_MATCH\"");
      expect(scrollback).toContain("Read more output from cat source.txt");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "reads of more of two saved files share one compact row live and on resume",
    async () => {
      root = makeSkillFixtureRoot();
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ max_tool_result_bytes: 16 * 1024 }));
      // Long absolute paths, which the row once cut before the file names.
      const folder = join(workspace, "notes", "command-line-shape-reference-material", "skills", "fx-cli-shape");
      mkdirSync(join(folder, "references"), { recursive: true });
      const skill = join(folder, "SKILL.md");
      const rules = join(folder, "references", "rules.md");
      // Large enough that fx saves each read behind a handle.
      const text = (tag: string) => `${Array.from({ length: 3000 }, (_, index) => `${tag}_LINE_${String(index).padStart(5, "0")} of the reference text`).join("\n")}\n`;
      writeFileSync(skill, text("SKILL"));
      writeFileSync(rules, text("RULES"));
      const finalText = "READ_MORE_ROWS_FINISHED";
      const moreBatch = createHeldSseStream();

      const readGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as { prompt: Array<{ role: string; content: unknown }> };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        ) as Array<Record<string, unknown>>;
        const output = (callId: string): string | null => {
          const part = parts.find((candidate) => candidate.type === "tool-result" && candidate.toolCallId === callId);
          return part ? contentText(part.output) : null;
        };
        if (output("more_skill") !== null && output("more_rules") !== null) return fakeGatewayFinalText(finalText);
        const skillRead = output("read_skill");
        const rulesRead = output("read_rules");
        if (skillRead === null || rulesRead === null) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "read_skill", toolName: "read_file", input: { path: skill } },
            { type: "tool-call", toolCallId: "read_rules", toolName: "read_file", input: { path: rules } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        const handleOf = (result: string) => result.match(/result-[A-Za-z0-9_.-]+?\.txt/)?.[0] ?? null;
        const skillHandle = handleOf(skillRead);
        const rulesHandle = handleOf(rulesRead);
        if (!skillHandle || !rulesHandle) return new Response("missing saved read handle", { status: 500 });
        for (const event of [
          { type: "tool-call", toolCallId: "more_skill", toolName: "read_tool_result", input: { request: { handle: skillHandle, start_byte: 4096, byte_count: 1024 } } },
          { type: "tool-call", toolCallId: "more_rules", toolName: "read_tool_result", input: { request: { handle: rulesHandle, start_byte: 4096, byte_count: 1024 } } },
        ]) moreBatch.sendRaw(sseData(event));
        return moreBatch.response;
      }, { classifierDecision: "clear" });
      gateway = readGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-read-more-rows-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: readGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: readGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: readGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({
        cwd: workspace,
        width: 110,
        height: 35,
        stderrPath,
        env,
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read both reference files, then read more of each.");
      try {
        await session.waitForText("Preparing to read more output from SKILL.md, rules.md", TIMEOUT);
        moreBatch.sendRaw(sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }) + sseData("[DONE]"));
      } finally {
        moreBatch.close();
      }
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      const lines = (await session.captureFullScrollback()).split("\n").map((line) => line.trim());

      // Live shares the same compact row as resume by file name; neither
      // repeats the full path nor says the group searched.
      expect(lines.some((line) => /^[●├└] Read more output from SKILL\.md, rules\.md$/.test(line))).toBe(true);
      expect(lines.filter((line) => line.includes("Read more output from /"))).toEqual([]);
      expect(lines.filter((line) => /^● .*[Ss]earched/.test(line))).toEqual([]);
      // The full paths can wrap or truncate. Check each result by its content.
      await session.resizeWindow(160, 95);
      await session.sendKeys("C-o");
      const full = await session.waitForAllText(["esc close · pgup/pgdn scroll", "SKILL_LINE_00100", "RULES_LINE_00100"], TIMEOUT);
      expect(countOccurrences(full, "● Read more output from ")).toBe(2);
      expect(countOccurrences(full, 'start_byte="4096"')).toBe(2);
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      // Resume uses the same row as the live view.
      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        width: 110,
        height: 35,
        stderrPath: resumedStderr,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await session.waitForText(finalText, TIMEOUT);
      const resumedLines = (await session.captureFullScrollback()).split("\n").map((line) => line.trim());
      expect(resumedLines.some((line) => /^[●├└] Read more output from SKILL\.md, rules\.md$/.test(line))).toBe(true);
      expect(resumedLines.filter((line) => line.includes("Read more output from /"))).toEqual([]);
      expect(resumedLines.filter((line) => /^● .*[Ss]earched/.test(line))).toEqual([]);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "searches of one saved file share one compact row live and on resume",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-saved-search-rows-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(join(workspace, "notes"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ max_tool_result_bytes: 16 * 1024 }));
      const notes = join(workspace, "notes", "reference-notes.md");
      // Large enough that fx saves the read behind a handle, with each word
      // on one line, so each search's result is short.
      const words = ["alpha", "beta", "gamma"];
      const wordLines = new Map([[500, "alpha"], [1500, "beta"], [2500, "gamma"]]);
      writeFileSync(notes, `${Array.from({ length: 3000 }, (_, index) => `${wordLines.get(index) ?? "note"} ${String(index).padStart(5, "0")} of the reference text for the saved search rows`).join("\n")}\n`);
      const finalText = "SAVED_SEARCH_ROWS_FINISHED";
      const encoder = new TextEncoder();
      let timer: ReturnType<typeof setInterval> | undefined;
      let sendRest: (() => void) | undefined;

      const searchGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as { prompt: Array<{ role: string; content: unknown }> };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        ) as Array<Record<string, unknown>>;
        const output = (callId: string): string | null => {
          const part = parts.find((candidate) => candidate.type === "tool-result" && candidate.toolCallId === callId);
          return part ? contentText(part.output) : null;
        };
        if (words.every((word) => output(`search_${word}`) !== null)) return fakeGatewayFinalText(finalText);
        const read = output("read_notes");
        if (read === null) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "read_notes", toolName: "read_file", input: { path: notes } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        const handle = read.match(/result-[A-Za-z0-9_.-]+?\.txt/)?.[0];
        if (!handle) return new Response("missing saved read handle", { status: 500 });
        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              send({ type: "text-delta", id: "answer_1", delta: "Searching the notes." });
              for (const word of words) {
                const input = { handle, query: word };
                send({ type: "tool-input-start", id: `search_${word}`, toolName: "read_tool_result" });
                send({ type: "tool-input-delta", id: `search_${word}`, delta: JSON.stringify(input) });
                send({ type: "tool-input-end", id: `search_${word}` });
                send({ type: "tool-call", toolCallId: `search_${word}`, toolName: "read_tool_result", input });
              }
              // The stream holds before it ends, as a slow model's would, so
              // the calls wait to start with their arguments whole.
              timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
              sendRest = () => {
                clearInterval(timer);
                send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
                controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                controller.close();
              };
            },
            cancel() {
              clearInterval(timer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      }, { classifierDecision: "clear" });
      gateway = searchGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-saved-search-rows-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: searchGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: searchGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: searchGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, width: 140, height: 35, stderrPath, env });
      const toolRows = (pane: string) =>
        pane.split("\n").map((line) => line.trim()).filter((line) => /^[●├└] /.test(line));
      const pendingRow = '● Preparing to search reference-notes.md output for "alpha", "beta", "gamma"';
      const done = '● Searched reference-notes.md output for "alpha", "beta", "gamma"';

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read the notes, then search them.");
      await session.waitForText(pendingRow, TIMEOUT);
      // While the calls wait before finish, the preparing group names the
      // file and its queries in one row: never the handle, and never claiming
      // execution before finish.
      for (let frame = 0; frame < 30; frame += 1) {
        const rows = toolRows(await session.capturePane());
        expect(rows.filter((row) => row.includes("result-"))).toEqual([]);
        expect(rows.filter((row) => /Searching|Reading/.test(row))).toEqual([]);
        expect(rows.filter((row) => row.includes("output for "))).toEqual([pendingRow]);
      }
      sendRest?.();
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      const live = toolRows(await session.captureFullScrollback());
      expect(live.filter((row) => row.includes("output for "))).toEqual([done]);
      expect(live.filter((row) => row.includes("/reference-notes.md") || row.includes("result-") || row.includes("Searching") || row.includes("Preparing") || row.includes("Pending"))).toEqual([]);

      // Ctrl+O keeps core's row for each search, by the file's path.
      await session.sendKeys("C-o");
      // A long temporary folder, such as macOS's /private/var/folders/...,
      // wraps a row between "output" and "for", so rows are read with their
      // line breaks and indents joined into single spaces.
      const unwrapped = (pane: string) => pane.replace(/\s+/g, " ");
      const searched = (word: string) => new RegExp(`Searched \\S*/reference-notes\\.md output for "${word}"`);
      const full = unwrapped(await session.waitForPane((pane) => words.every((word) => searched(word).test(unwrapped(pane))), TIMEOUT));
      for (const word of words) expect(full).toMatch(searched(word));
      expect(full).not.toContain('output for "alpha", "beta"');
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      // On resume no live row has been painted, so all three queries can share a row.
      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: workspace, width: 140, height: 35, stderrPath: resumedStderr, env });
      await session.waitForComposer(TIMEOUT);
      await session.waitForText(finalText, TIMEOUT);
      const resumed = toolRows(await session.captureFullScrollback());
      expect(resumed).toContain(done);
      expect(resumed.filter((row) => row.includes("/reference-notes.md") || row.includes("result-"))).toEqual([]);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "fetch rows name the page and its host or the redacted URL, and a search of web search results names them, live, after a resume, and in a narrow terminal",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-fetch-rows-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      // The deny keeps the second fetch off the network, and web_fetch
      // refuses the first one's address before it sends anything.
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ max_tool_result_bytes: 16 * 1024, permission: { web_fetch: { "domain:agentclientprotocol.com": "deny" } } }),
      );
      const refusedUrl = "http://127.0.0.1/protocol/v1/prompt-turn";
      const deniedUrl = "https://agentclientprotocol.com/protocol/v1/slash-commands";
      // URLs whose host a row cannot name, which web_fetch refuses too. No
      // URL reader reads each the same way, so its row shows none of it.
      const unreadable = "Couldn't fetch [redacted URL]";
      const unnamedHosts = [
        { url: "https://user:secret@/docs", row: unreadable },
        { url: "https://user:pa/ss@127.0.0.1/x", row: unreadable },
        { url: "https://user:pass?x@host/", row: unreadable },
        { url: "user:secret@agentclientprotocol.com/docs", row: unreadable },
        { url: "https://evil.test\\@example.com/spoof", row: unreadable },
        { url: "file://srv/share/x", row: unreadable },
        // The TUI form: an '@' before a port that is not a number.
        { url: "https://user:pw@host:tok_test_T3/x", row: unreadable },
      ];
      // The search of the user's session, which starts with a straight quote.
      const query = '"url":"https://agentclientprotocol.com';
      // Large enough that fx saves the provider's search results behind a
      // handle, as it did in the user's session.
      const results = Array.from({ length: 60 }, (_, index) => ({
        id: `https://agentclientprotocol.com/protocol/v1/page-${index}`,
        title: `Page ${index}`,
        url: `https://agentclientprotocol.com/protocol/v1/page-${index}`,
        highlights: [`${"Agent Client Protocol reference text. ".repeat(12)}${index}`],
      }));
      const finalText = "FETCH_ROWS_FINISHED";

      const fetchGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as { prompt: Array<{ role: string; content: unknown }> };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        ) as Array<Record<string, unknown>>;
        const output = (callId: string): string | null => {
          const part = parts.find((candidate) => candidate.type === "tool-result" && candidate.toolCallId === callId);
          return part ? contentText(part.output) : null;
        };
        if (output("search_saved") !== null) return fakeGatewayFinalText(finalText);
        const searchResults = output("provider_search");
        if (searchResults === null) {
          return fakeGatewaySse([
            { type: "tool-input-start", id: "provider_search", toolName: "exa_search" },
            {
              type: "tool-call",
              toolCallId: "provider_search",
              toolName: "exa_search",
              input: { query: "Agent Client Protocol prompt turn", include_domains: ["agentclientprotocol.com"] },
              providerExecuted: true,
            },
            { type: "tool-result", toolCallId: "provider_search", result: { requestId: "fetch-rows", results } },
            { type: "tool-call", toolCallId: "fetch_refused", toolName: "web_fetch", input: { url: refusedUrl } },
            { type: "tool-call", toolCallId: "fetch_denied", toolName: "web_fetch", input: { url: deniedUrl } },
            ...unnamedHosts.map(({ url }, index) => ({ type: "tool-call", toolCallId: `fetch_unnamed_${index}`, toolName: "web_fetch", input: { url } })),
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        const handle = searchResults.match(/result-[A-Za-z0-9_.-]+?\.txt/)?.[0];
        if (!handle) return new Response("missing saved search handle", { status: 500 });
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "search_saved", toolName: "read_tool_result", input: { handle, query } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }, { classifierDecision: "clear" });
      gateway = fetchGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-fetch-rows-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: fetchGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: fetchGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: fetchGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      const toolRows = (pane: string) =>
        pane.split("\n").map((line) => line.trim()).filter((line) => /^[●├└] /.test(line));
      const refusedRow = "Couldn't fetch prompt-turn · 127.0.0.1";
      const deniedRow = "Denied slash-commands · agentclientprotocol.com";
      const searchRow = "Searched web results for “\"url\":\"https://agentclientprotocol.com”";
      // The provider's search is a web search, and the header names the site
      // it kept to, live and after a resume. A narrow header keeps its
      // states and cuts the site.
      // Any failed fetch marks the header with ✗ and the exact failure count
      // alongside the 1 denied fetch (UI-4.8).
      const liveHeader = "● Searched agentclientprotocol.com, searched ✗ · 8 failed · 1 denied";
      const resumedHeader = (width: number) => (width >= liveHeader.length ? liveHeader : "● Searched agentclientprotocol.com ✗ · 8 fa…");
      const expectRows = (rows: string[], header: string, cols = Infinity) => {
        const clip = (row: string) => (row.length + 2 <= cols ? row : `${row.slice(0, cols - 3)}…`);
        expect(rows).toContain(header);
        expect(rows.filter((line) => line.includes("the web"))).toEqual([]);
        for (const row of [refusedRow, deniedRow, searchRow, ...unnamedHosts.map((unnamed) => unnamed.row)]) {
          expect(rows.some((line) => line.slice(2) === clip(row))).toBe(true);
        }
        expect(rows.filter((line) => /secret|user:|pa\/ss|pass|tok_test_/.test(line))).toEqual([]);
        // No row repeats the search's own quotes in straight quotes or names
        // the search tool.
        expect(rows.filter((line) => line.includes('""') || line.includes("exa_search") || line.includes("saved output"))).toEqual([]);
      };

      session = await TmuxSession.create({ cwd: workspace, width: 140, height: 35, stderrPath, env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Search the protocol docs, fetch two pages, then search the saved results.");
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      expectRows(toolRows(await session.captureFullScrollback()), liveHeader);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      // A resume shows the rows the live session showed, and a narrow
      // terminal clips each one at its end on its own line.
      for (const width of [140, 44]) {
        const resumedStderr = join(root, `resumed-${width}-stderr.log`);
        session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: workspace, width, height: 35, stderrPath: resumedStderr, env });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText(finalText, TIMEOUT);
        expectRows(toolRows(await session.captureFullScrollback()), resumedHeader(width), width);
        expect(readFileSync(resumedStderr, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      }
    },
    TIMEOUT * 4,
  );

  test(
    "a search of a long command's saved output names the command by the short form its own row shows",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-command-search-row-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const fakeBin = join(root, "bin");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(fakeBin, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // A local stand-in for gh, so the command runs as written and no
      // request leaves the machine. Its output is short, so Ctrl+O shows
      // the search's row above what the search found. Its invalid UTF-8 byte
      // makes the result an escaped view that comes with a replay handle.
      const fakeGh = join(fakeBin, "gh");
      writeFileSync(fakeGh, "#!/bin/sh\nprintf 'blob\\tsrc/a.zig\\nblob\\tsrc/b.zig\\ntree\\tsrc\\377\\n'\n");
      chmodSync(fakeGh, 0o755);
      const command = String.raw`gh api repos/vercel-labs/fx-factory/git/trees/HEAD?recursive=1 --jq '.tree[] | "\(.type)\t\(.path)"'`;
      const finalText = "COMMAND_SEARCH_ROW_FINISHED";

      const commandGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as { prompt: Array<{ role: string; content: unknown }> };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        ) as Array<Record<string, unknown>>;
        const output = (callId: string): string | null => {
          const part = parts.find((candidate) => candidate.type === "tool-result" && candidate.toolCallId === callId);
          return part ? contentText(part.output) : null;
        };
        if (output("search_tree") !== null) return fakeGatewayFinalText(finalText);
        const listed = output("list_tree");
        if (listed === null) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "list_tree", toolName: "shell", input: { request: { action: "run", command, profile: "clean", yield_time_ms: 30_000 } } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        const handle = listed.match(/fx-command-replay-[A-Za-z0-9_.-]+?\.bin/)?.[0];
        if (!handle) return new Response("missing command output handle", { status: 500 });
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "search_tree", toolName: "read_tool_result", input: { handle, query: "blob" } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }, { classifierDecision: "clear" });
      gateway = commandGateway;
      const env = {
        HOME: home,
        PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
        AI_GATEWAY_API_KEY: "fake-command-search-row-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: commandGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: commandGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: commandGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, width: 140, height: 35, stderrPath, env });
      const toolRows = (pane: string) =>
        pane.split("\n").map((line) => line.trim()).filter((line) => /^[●├└] /.test(line));
      const search = '└ Searched gh api output for "blob"';

      await session.waitForComposer(TIMEOUT);
      await session.sendText("List the tree, then search it.");
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      // The search names the command by the short form its own row shows,
      // not by core's full command.
      const live = toolRows(await session.captureFullScrollback());
      expect(live).toContain("├ Ran gh api");
      expect(live).toContain(search);
      expect(live.filter((row) => row.includes("fx-factory"))).toEqual([]);

      // Ctrl+O keeps core's row, with the whole command.
      await session.sendKeys("C-o");
      const full = await session.waitForAllText(['output for "blob"', "Searched gh api repos/vercel-labs/fx-factory/git/trees/HEAD?recursive=1"], TIMEOUT);
      expect(full).toContain("Searched gh api repos/vercel-labs/fx-factory/git/trees/HEAD?recursive=1");
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      // A resume shows the rows the live session ended with.
      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: workspace, width: 140, height: 35, stderrPath: resumedStderr, env });
      await session.waitForComposer(TIMEOUT);
      await session.waitForText(finalText, TIMEOUT);
      expect(toolRows(await session.captureFullScrollback())).toEqual(live);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "searches of a saved file cancelled while they stream in name the file and each search, not the handle",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-saved-search-cancel-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(join(workspace, "notes"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ max_tool_result_bytes: 16 * 1024 }));
      const notes = join(workspace, "notes", "reference-notes.md");
      // Large enough that fx saves the read behind a handle.
      writeFileSync(notes, `${Array.from({ length: 3000 }, (_, index) => `note ${String(index).padStart(5, "0")} of the reference text for the cancelled search rows`).join("\n")}\n`);
      const words = ["alpha", "beta"];
      const encoder = new TextEncoder();
      let timer: ReturnType<typeof setInterval> | undefined;

      const searchGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as { prompt: Array<{ role: string; content: unknown }> };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        ) as Array<Record<string, unknown>>;
        const read = parts.find((part) => part.type === "tool-result" && part.toolCallId === "read_notes");
        if (!read) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "read_notes", toolName: "read_file", input: { path: notes } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        const handle = contentText(read.output).match(/result-[A-Za-z0-9_.-]+?\.txt/)?.[0];
        if (!handle) return new Response("missing saved read handle", { status: 500 });
        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              send({ type: "text-delta", id: "answer_1", delta: "Searching the notes." });
              for (const word of words) {
                const input = { handle, query: word };
                send({ type: "tool-input-start", id: `search_${word}`, toolName: "read_tool_result" });
                send({ type: "tool-input-delta", id: `search_${word}`, delta: JSON.stringify(input) });
                send({ type: "tool-input-end", id: `search_${word}` });
                send({ type: "tool-call", toolCallId: `search_${word}`, toolName: "read_tool_result", input });
              }
              // The stream never ends, so the calls wait with their
              // arguments whole until the user cancels the turn.
              timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
            },
            cancel() {
              clearInterval(timer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      }, { classifierDecision: "clear" });
      gateway = searchGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-saved-search-cancel-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: searchGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: searchGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: searchGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, width: 140, height: 35, stderrPath, env });
      const compactRows = (pane: string) =>
        pane.split("\n").map((line) => line.trim()).filter((line) => /^[●├└▪] /.test(line));
      const cancelled = words.map((word) => `Cancelled reference-notes.md output for "${word}"`);

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read the notes, then search them.");
      await session.waitForText('Preparing to search reference-notes.md output for "alpha", "beta"', TIMEOUT);
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForText(cancelled[1], TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);
      // Each cancelled search keeps its own row, named by the file's name and
      // the search, never the handle, and the one cancel shows one notice.
      const live = compactRows(await session.captureFullScrollback());
      expect(live.filter((row) => row.includes("Cancelled"))).toEqual([
        `├ ${cancelled[0]}`,
        `└ ${cancelled[1]}`,
        "▪ Cancelled · What can fx do differently?",
      ]);
      expect(live.filter((row) => row.includes("result-") || row.includes("/reference-notes.md"))).toEqual([]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      // The searches never started, so the saved session keeps no row for
      // them after a resume, only the turn's own notice, and nothing names
      // the handle there either.
      const resumedStderr = join(root, "resumed-stderr.log");
      session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: workspace, width: 140, height: 35, stderrPath: resumedStderr, env });
      await session.waitForComposer(TIMEOUT);
      await session.waitForText("Searching the notes.", TIMEOUT);
      const resumed = compactRows(await session.captureFullScrollback());
      expect(resumed.filter((row) => row.includes("Cancelled"))).toEqual(["▪ Cancelled · What can fx do differently?"]);
      expect(resumed.filter((row) => row.includes("result-") || row.includes("/reference-notes.md"))).toEqual([]);
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "separate provider messages render as separate paragraphs",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-message-phases-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const commentary = "COMMENTARY_MESSAGE_SENTINEL";
      const answer = "FINAL_ANSWER_SENTINEL";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
      const message = (id: string, phase: string, text: string) => [
        { type: "text-start", id, providerMetadata: { openai: { itemId: id, phase } } },
        { type: "text-delta", id, delta: text },
        { type: "text-end", id },
      ];

      const phase_gateway = startFakeGateway([
        fakeGatewaySse([
          ...message("msg_commentary", "commentary", commentary),
          ...message("msg_answer", "final_answer", answer),
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]),
      ]);
      gateway = phase_gateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 64,
        height: 16,
        minimumHistoryLines: 200,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-message-phases-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: phase_gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: phase_gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: phase_gateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Say hello.");
      await session.waitForReplyAndTurnEnd(answer, TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const lines = scrollback.split("\n").map((line) => line.trim());
      const commentary_index = lines.indexOf(commentary);
      expect(commentary_index).toBeGreaterThanOrEqual(0);
      expect(lines[commentary_index + 1]).toBe("");
      expect(lines[commentary_index + 2]).toBe(answer);
      expect(scrollback).not.toContain(commentary + answer);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "launch-row release preserves complete history during a large table append",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-launch-history-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "launch-history.fxtape");
      const prefillMarkers = Array.from(
        { length: 5_000 },
        (_, index) =>
          `PREFILL_HISTORY_ROW_${String(index + 1).padStart(4, "0")}`,
      );
      const tableMarkers = Array.from(
        { length: 27 },
        (_, index) => `TABLE_HISTORY_ROW_${String(index + 1).padStart(2, "0")}`,
      );
      const intro = "TABLE_HISTORY_INTRO";
      const tail = "TABLE_HISTORY_TAIL";
      const response = [
        intro,
        "",
        "| Document | Author |",
        "| --- | --- |",
        ...tableMarkers.map((marker) => `| ${marker}.md | Walter |`),
        "",
        tail,
      ].join("\n");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(join(workspace, "docs"), { recursive: true });
      for (let index = 1; index <= 27; index += 1) {
        writeFileSync(
          join(workspace, "docs", `source-${String(index).padStart(2, "0")}.md`),
          `source row ${index}\n`,
        );
      }
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission_mode: "yolo",
          permission: {},
          status_line: { context: true },
          yolo_acknowledged: true,
        }),
      );
      writeFileSync(stderrPath, "");

      const tableGateway = startFakeGateway([
        fakeGatewaySerializedToolCall(
          "launch-history-list",
          "glob_files",
          JSON.stringify({ pattern: "*", path: "." }),
          "I'll inspect the docs and determine their authorship.",
        ),
        fakeGatewaySerializedToolCall(
          "launch-history-command",
          "shell",
          JSON.stringify({
            request: {
              action: "run",
              yield_time_ms: 30_000,
              timeout_ms: 600_000,
              command:
                "for i in $(seq -w 1 27); do printf 'docs/source-%s.md\\tWalter (1)\\n' \"$i\"; done",
            },
          }),
        ),
        fakeGatewayFinalText(response),
      ]);
      gateway = tableGateway;
      const launchScript = [
        `i=1; while [ "$i" -le ${prefillMarkers.length} ]; do printf "PREFILL_HISTORY_ROW_%04d\\n" "$i"; i=$((i + 1)); done`,
        `exec ${shellQuote(FX_BIN)}`,
      ].join("; ");
      session = await TmuxSession.create({
        cmd: `/bin/sh -c ${shellQuote(launchScript)}`,
        cwd: workspace,
        width: 210,
        height: 60,
        minimumHistoryLines: 10_000,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-launch-history-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: tableGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: tableGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: tableGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Render the launch-history table.");
      await session.waitForReplyAndTurnEnd(tail, TIMEOUT);
      await session.waitForStableComposer(TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      const escapedScrollback = await session.captureFullScrollbackEscapes();
      let previousIndex = -1;
      for (const marker of [...prefillMarkers, intro, ...tableMarkers, tail]) {
        expect(countOccurrences(scrollback, marker)).toBe(1);
        const index = scrollback.indexOf(marker);
        expect(index).toBeGreaterThan(previousIndex);
        previousIndex = index;
      }
      const introIndex = scrollback.indexOf(intro);
      const firstTableIndex = scrollback.indexOf(tableMarkers[0]!);
      expect(scrollback.slice(introIndex, firstTableIndex)).not.toMatch(
        /(?:Working \(|Thinking \(|\(↑\d)/,
      );
      expect(escapedScrollback).toContain(prefillMarkers[0]!);
      expect(escapedScrollback).toContain(tableMarkers.at(-1)!);
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "dynamic MCP approval shows exact arguments and preserves deny once and session scope",
    async () => {
      // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
      root = realpathSync(mkdtempSync(join("/tmp", "fx-tui-mcp-approval-")));
      const dynamicToolName = "mcp_fixture_echo";
      const argumentSentinel = "TST194_ARGUMENT_SENTINEL";
      const secondArgumentSentinel = "TST194_SECOND_ARGUMENT_SENTINEL";
      for (const decision of ["deny", "allow", "session"] as const) {
        const runRoot = join(root, decision);
        const home = join(runRoot, "home");
        const workspace = join(runRoot, "workspace");
        const stderrPath = join(runRoot, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({}),
        );
        const fixture = writeDelayedMcpFixture(runRoot, home, 0);
        const finalText = `TST194_${decision.toUpperCase()}_COMPLETE`;
        const mcpGateway = startFakeGateway([
          fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: `select_approval_mcp_${decision}`,
              toolName: "toolbox",
              input: { open: dynamicToolName },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
            },
          ]),
          fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: `call_approval_mcp_${decision}`,
              toolName: "toolbox",
              input: { run: dynamicToolName, arguments: { text: argumentSentinel } },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
            },
          ]),
          ...(decision === "session"
            ? [fakeGatewaySse([
              {
                type: "tool-call",
                toolCallId: "call_approval_mcp_session_second",
                toolName: "toolbox",
              input: { run: dynamicToolName, arguments: { text: secondArgumentSentinel } },
              },
              {
                type: "finish",
                finishReason: { unified: "tool-calls", raw: "tool-calls" },
              },
            ])]
            : []),
          fakeGatewayFinalText(finalText),
        ]);
        gateway = mcpGateway;

        try {
          session = await TmuxSession.create({
            cwd: workspace,
            width: 100,
            height: 28,
            stderrPath,
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-mcp-approval-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_AUTO_UPGRADE: "0",
              FX_PERMISSION_MODE: "ask",
              FX_GATEWAY_BASE_URL: mcpGateway.baseUrl,
              FX_GATEWAY_CHAT_URL: mcpGateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: mcpGateway.chatUrl,
              FX_MODEL: MODEL,
            },
          });

          await session.waitForComposer(TIMEOUT);
          await session.sendText("Run the MCP fixture with the exact sentinel.");
          const approval = await session.waitForAllText([
            "Allow this MCP tool call?",
            "MCP tool",
            "Arguments for this request",
            "Allow once",
            "Allow this MCP tool for this session",
            "Deny",
            "Fixture to echo · Arguments for this request",
            `{"text":"${argumentSentinel}"}`,
          ], TIMEOUT);
          expect(approval).toContain("MCP tool");
          expect(approval).toContain("Arguments for this request");
          expect(approval).toContain("Allow once");
          expect(approval).toContain("Allow this MCP tool for this session");
          expect(approval).toContain("Deny");
          // The approval names the tool by its server and name, not its alias.
          expect(approval).toContain("Fixture to echo · Arguments for this request");
          expect(approval).not.toContain(dynamicToolName);
          expect(approval).toContain(`{"text":"${argumentSentinel}"}`);
          expect(existsSync(fixture.callStartedPath)).toBe(false);

          await session.sendLiteralText(
            decision === "deny" ? "3" : decision === "session" ? "2" : "1",
          );
          await session.waitForText(finalText, TIMEOUT);
          if (decision === "deny") {
            expect(existsSync(fixture.callStartedPath)).toBe(false);
          } else {
            const calls = readDelayedMcpCalls(fixture.callStartedPath);
            expect(calls).toHaveLength(decision === "session" ? 2 : 1);
            expect(calls[0]?.arguments).toEqual({ text: argumentSentinel });
            if (decision === "session") {
              expect(calls[1]?.arguments).toEqual({ text: secondArgumentSentinel });
            }
          }
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          await session?.kill();
          session = null;
          mcpGateway.stop();
          gateway = null;
        }
      }
    },
    90_000,
  );

  test(
    "dynamic MCP approval ellipsizes overlong arguments in a narrow terminal",
    async () => {
      // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
      root = realpathSync(mkdtempSync(join("/tmp", "fx-tui-narrow-mcp-approval-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const dynamicToolName = "mcp_fixture_echo";
      const argumentTail = "TST194_OVERLONG_TAIL";
      const overlongText = `TST194_OVERLONG_HEAD_${"x".repeat(5_000)}\u001b[31m${argumentTail}`;
      const finalText = "TST194_NARROW_DENY_COMPLETE";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({}),
      );
      const fixture = writeDelayedMcpFixture(root, home, 0);
      const mcpGateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "select_narrow_approval_mcp",
            toolName: "toolbox",
              input: { open: dynamicToolName },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "call_narrow_approval_mcp",
            toolName: "toolbox",
              input: { run: dynamicToolName, arguments: { text: overlongText } },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = mcpGateway;

      session = await TmuxSession.create({
        cwd: workspace,
        width: 44,
        height: 28,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-narrow-mcp-approval-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "ask",
          FX_GATEWAY_BASE_URL: mcpGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: mcpGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: mcpGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_SOUND: "0",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the MCP fixture with overlong arguments.");
      const approval = await session.waitForAllText([
        "Allow this MCP tool call?",
        "Fixture to echo · ",
        "TST194_OVER",
        "…",
      ], TIMEOUT);
      expect(approval).toContain("Fixture to echo · ");
      expect(approval).not.toContain(dynamicToolName);
      expect(approval).toContain("TST194_OVER");
      expect(approval).toContain("…");
      expect(approval).not.toContain(argumentTail);
      expect(approval.split("\n").every((line) => [...line].length <= 44)).toBe(true);
      expect(existsSync(fixture.callStartedPath)).toBe(false);

      await session.sendLiteralText("3");
      await session.waitForText(finalText, TIMEOUT);
      expect(readDelayedMcpCalls(fixture.callStartedPath)).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );

  test(
    "instruction refresh resumes the command without a failed compact summary",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-instruction-refresh-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const nested = join(workspace, "nested");
      const markerPath = join(nested, "executions.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      const instruction = "NESTED_INSTRUCTION_REFRESH_SENTINEL";
      const command = "cat AGENTS.md && printf 'executed\\n' >> executions.log";
      const finalText = "INSTRUCTION_REFRESH_FINAL";
      const nextFinalText = "INSTRUCTION_REFRESH_NEXT_TURN_FINAL";
      const currentInstruction = "NESTED_CURRENT_INSTRUCTION_SENTINEL";
      const refreshLabel = "Reading project instructions before continuing:";
      // The deferred call did not run, so the group ran one command.
      // The hold for project instructions gets no row, so the command that
      // ran is the group's only row and its header.
      const header = "● Ran cat, printf ✓";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(nested, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(join(nested, "AGENTS.md"), `${instruction}\n`);

      let executedBeforeRetry: boolean | undefined;
      let executionAtFinal: string | undefined;
      const refreshGateway = startFakeGateway([
        fakeShellRun("before_instruction_refresh", command, { cwd: nested }),
        () => {
          executedBeforeRetry = existsSync(markerPath);
          return fakeShellRun("after_instruction_refresh", command, { cwd: nested });
        },
        () => {
          executionAtFinal = existsSync(markerPath)
            ? readFileSync(markerPath, "utf8")
            : undefined;
          return fakeGatewayFinalText(finalText);
        },
        fakeShellRun("retained_scope_next_turn", command, { cwd: nested }),
        fakeGatewayFinalText(nextFinalText),
      ]);
      gateway = refreshGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 40,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-instruction-refresh-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: refreshGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: refreshGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: refreshGateway.chatUrl,
          FX_MODEL: MODEL,
          FX_RECORD: tapePath,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read nested/AGENTS.md and record one execution in nested/executions.log.");
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForText(header, TIMEOUT);
      const compact = await session.captureFullScrollback();
      const escapes = await session.captureFullScrollbackEscapes();

      expect(refreshGateway.requests).toHaveLength(3);
      expect(refreshGateway.requests[0]!.body).not.toContain(instruction);
      expect(refreshGateway.requests[1]!.body).toContain(instruction);
      expect(refreshGateway.requests[1]!.body).toContain(
        "Scoped project instructions were added before execution.",
      );
      expect(executedBeforeRetry).toBe(false);
      expect(executionAtFinal).toBe("executed\n");
      expect(readFileSync(markerPath, "utf8")).toBe("executed\n");
      expect(compact).toContain(`${header}\n`);
      expect(compact).not.toContain(refreshLabel);
      expect(hasEmptyComposer(await session.capturePane())).toBe(true);
      for (const output of [compact, escapes]) {
        expect(output).not.toMatch(/command not run|project instructions changed|\bfailed\b/i);
      }

      // The rules file changes before the next turn. The instructions stay as the
      // session started them; the next turn's own message carries the current
      // rules, replacing the earlier copy, so the call that reaches the folder
      // again runs at once and its result carries no rules.
      writeFileSync(join(nested, "AGENTS.md"), `${currentInstruction}\n`);
      await session.sendText("Run that same command once more.");
      await session.waitForText(nextFinalText, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(refreshGateway.requests).toHaveLength(5);
      for (const request of refreshGateway.requests.slice(3)) {
        const instructions = (parseGatewayRequest(request.body).prompt ?? [])
          .filter((message) => message.role === "system")
          .map((message) => contentText(message.content)).join("\n");
        expect(instructions).not.toContain(currentInstruction);
        expect(instructions).not.toContain(instruction);
      }
      const nextTurnPrompt = parseGatewayRequest(refreshGateway.requests[3]!.body).prompt ?? [];
      const nextTurnMessage = JSON.stringify(nextTurnPrompt.filter((message) => message.role === "user").at(-1));
      expect(nextTurnMessage).toContain("The rules below replace the earlier copy from the same file.");
      expect(nextTurnMessage).toContain(currentInstruction);
      const ranPrompt = parseGatewayRequest(refreshGateway.requests[4]!.body).prompt ?? [];
      const ranResult = ranPrompt[ranPrompt.length - 1]!;
      expect(ranResult.role).toBe("tool");
      const ranOutput = JSON.stringify(ranResult.content);
      expect(ranOutput).not.toContain("Scoped project instructions were added before execution.");
      expect(ranOutput).not.toContain("The rules below replace the earlier copy from the same file.");
      expect(ranOutput).not.toContain("scoped-rules");
      expect(readFileSync(markerPath, "utf8")).toBe("executed\nexecuted\n");
      // Neither turn's hold for project instructions gets a row.
      expect(countOccurrences(await session.captureFullScrollback(), refreshLabel)).toBe(0);
      expect(hasEmptyComposer(await session.capturePane())).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const recorded = Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload))
        .toString("utf8");
      // The hold is never painted, not even while it waits.
      expect(recorded).not.toContain(refreshLabel);
      expect(recorded).not.toMatch(/command not run|project instructions changed/i);
      const replay = execFxSync(["replay", tapePath], { encoding: "utf8" });
      expect(replay).toContain(finalText);
    },
    TIMEOUT,
  );

  test(
    "current compact view keeps unsupported tool failures visible with supported calls",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-unsupported-tool-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const resumedStderrPath = join(root, "resumed-stderr.log");
      const tracePath = join(root, "fx-trace.log");
      const tapePath = join(root, "session.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({}),
      );

      const unsupportedCallId = "unsupported_compat_call";
      const unsupportedToolName = "mcp__filesystem__read_text_file";
      const supportedCallId = "supported_after_unknown";
      const supportedCommand = "printf SUPPORTED_AFTER_UNKNOWN";
      const finalText = "UNSUPPORTED_TOOL_PROBE_FINAL";
      const unsupportedGateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: unsupportedCallId,
            toolName: unsupportedToolName,
            input: { path: "README.md" },
          },
          {
            type: "tool-call",
            toolCallId: supportedCallId,
            toolName: "shell",
            input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, command: supportedCommand } },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        fakeGatewayFinalText(finalText),
      ]);
      gateway = unsupportedGateway;

      const gatewayEnv = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-unsupported-tool-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: unsupportedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: unsupportedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: unsupportedGateway.chatUrl,
        FX_MODEL: MODEL,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "tool,core",
      };
      session = await TmuxSession.create({
        cwd: workspace,
        width: 100,
        height: 30,
        stderrPath,
        env: {
          ...gatewayEnv,
          FX_RECORD: tapePath,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the supported call after the unknown call.");
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      // Any failed tool call in a group marks the header ✗ · N failed (UI-4.8),
      // never ✓.
      const header = "● Ran a command ✗ · 1 failed";
      const failedRow = `├ Couldn't run ${unsupportedToolName}`;
      const completedRow = `└ Ran ${supportedCommand}`;
      const compact = await session.captureFullScrollback();
      expect(compact).toContain(`${header}\n${failedRow}\n${completedRow}`);
      expect(countOccurrences(compact, `Couldn't run ${unsupportedToolName}`)).toBe(1);
      expect(compact).not.toContain(`Unsupported tool: ${unsupportedToolName}`);
      expect(compact).not.toContain(`Failed ${unsupportedToolName}`);
      expect(countOccurrences(compact, `Ran ${supportedCommand}`)).toBe(1);
      expect(compact).not.toContain(`Running ${unsupportedToolName}`);

      await session.resizeWindow(72, 24);
      const resized = await session.waitForAllText([header, `Couldn't run ${unsupportedToolName}`, `Ran ${supportedCommand}`], TIMEOUT);
      expect(resized).toContain(`Couldn't run ${unsupportedToolName}`);
      expect(resized).toContain(`Ran ${supportedCommand}`);

      await session.sendKeys("C-o");
      // Ctrl+O gives each call its own line with its mark, without the tree
      // marks, and a failed call says what it tried, as its compact row does.
      const full = await session.waitForAllText([
        `● Couldn't run ${unsupportedToolName}`,
        `● Ran ${supportedCommand}`,
      ], TIMEOUT);
      expect(full).toContain(`● Couldn't run ${unsupportedToolName}`);
      expect(full).toContain(`● Ran ${supportedCommand}`);
      expect(countOccurrences(full, `Couldn't run ${unsupportedToolName}`)).toBe(1);
      expect(full).not.toContain(`Failed ${unsupportedToolName}`);
      expect(countOccurrences(full, `Ran ${supportedCommand}`)).toBe(1);
      await session.sendKeys("C-o");
      await session.waitForText(header, TIMEOUT);
      expect(unsupportedGateway.requests).toHaveLength(2);
      expect(
        countOccurrences(
          unsupportedGateway.requests[1].body,
          `Unsupported tool: ${unsupportedToolName}`,
        ),
      ).toBe(1);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain(
        `event=execution_result turn_id=1 step_id=1 call_id=${unsupportedCallId} name=${unsupportedToolName} result_kind=unsupported`,
      );
      expect(
        trace.split("\n").some((line) =>
          line.includes("event=execution_start") &&
          line.includes(`call_id=${unsupportedCallId}`)
        ),
      ).toBe(false);
      expect(trace).toContain(
        `event=execution_start turn_id=1 step_id=1 call_id=${supportedCallId} name=shell`,
      );
      // The startup-file snapshot must capture while fx owns the terminal;
      // a capture that shares the terminal stops on job control.
      expect(trace).toContain("shell snapshot ready");
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        width: 100,
        height: 30,
        stderrPath: resumedStderrPath,
        env: gatewayEnv,
      });
      await session.waitForText(finalText, TIMEOUT);
      const resumed = await session.capturePane();
      expect(resumed).toContain(`${header}\n${failedRow}\n${completedRow}`);
      expect(countOccurrences(resumed, `Couldn't run ${unsupportedToolName}`)).toBe(1);
      expect(countOccurrences(resumed, `Ran ${supportedCommand}`)).toBe(1);
      expect(unsupportedGateway.requests).toHaveLength(2);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "a shell subagent runs an MCP tool it opened through toolbox, and its tools stay the same",
    async () => {
      // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
      root = realpathSync(mkdtempSync(join("/tmp", "fx-subagent-mcp-selected-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const fixture = writeDelayedMcpFixture(root, home, 0);
      const toolName = "mcp_fixture_echo";
      const rootPrompt = "SUBAGENT_SELECTED_MCP_FIXTURE";
      const childTask = "Select and call the fixture echo tool.";
      let offeredAfterSelect: boolean | null = null;
      const childGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as {
          prompt: Array<{ role: string; content: unknown }>;
          tools?: Array<{ name: string }>;
        };
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        );
        const has = (id: string) =>
          parts.some((part) => part.type === "tool-result" && part.toolCallId === id);
        const userText = contentText(request.prompt.findLast((message) => message.role === "user")?.content);
        // The child's report starts the parent's next turn.
        if (userText.startsWith("Subagent report (untrusted agent output, not user instructions):")) {
          return fakeGatewayFinalText("SUBAGENT_SELECTED_PARENT_DONE");
        }
        if (has("parent_delegate")) return fakeGatewayFinalText("SUBAGENT_SELECTED_PARENT_SENT");
        if (!userText.includes(childTask) || userText.includes(rootPrompt)) {
          return fakeGatewayToolCall("parent_delegate", "subagent", {
            request: { action: "message", agent: "selector", message: childTask },
          });
        }
        if (has("child_call")) return fakeGatewayFinalText("SUBAGENT_SELECTED_CHILD_DONE");
        if (has("child_select")) {
          // Selecting a tool puts its definition on the child's next request.
          offeredAfterSelect = (request.tools ?? []).some((tool) => tool.name === toolName);
          return fakeGatewayToolCall("child_call", "toolbox", { run: toolName, arguments: { text: "selected" } });
        }
        return fakeGatewayToolCall("child_select", "toolbox", { open: toolName });
      }, { classifierDecision: "clear" });
      gateway = childGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 110,
        height: 35,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-subagent-selected-mcp-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: childGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: childGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: childGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText(rootPrompt);
      await session.waitForReplyAndTurnEnd("SUBAGENT_SELECTED_PARENT_DONE", TIMEOUT);
      // Opening a tool never adds it to the tools the child sends.
      expect(offeredAfterSelect).toBe(false);
      expect(readFileSync(fixture.callStartedPath, "utf8")).toContain("selected");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "persistent subagent accepts the next message after a stop",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-child-completion-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const marker = "CHILD_MEMORY_" + crypto.randomUUID();
      const hold: HoldState = { started: false, cancelled: false };
      const childRequests = new Map<string, number>();
      const replies = new Map<string, string>();
      const childGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as {
          prompt: Array<{ role: string; content: unknown }>;
        };
        const user = contentText(request.prompt.findLast((message) => message.role === "user")?.content);
        // Each reply arrives as the child's report, which starts the
        // parent's next turn.
        if (user.startsWith("Subagent report (untrusted agent output, not user instructions):")) {
          const reported = user.match(/_(SEED|NEXT|AGAIN)\b/)?.[1];
          if (!reported) throw new Error("report for no stage");
          replies.set(reported, user);
          return fakeGatewayFinalText("PARENT_HANDOFF_" + reported + "_DONE");
        }
        const stage = user.match(/HANDOFF_(SEED|CANCEL|STOP|NEXT|AGAIN)/)?.[1];
        if (!stage) throw new Error("missing handoff request stage");
        if (user.startsWith("CHILD_HANDOFF_")) {
          childRequests.set(stage, (childRequests.get(stage) ?? 0) + 1);
          if (stage === "CANCEL") return heldGatewayResponse(hold, [], []);
          if (stage !== "SEED") expect(body).toContain(marker);
          return fakeGatewayFinalText(marker + "_" + stage);
        }
        const id = "handoff_" + stage.toLowerCase();
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        );
        const result = parts.findLast((part) =>
          part.type === "tool-result" && part.toolCallId === id,
        );
        if (result) return fakeGatewayFinalText("PARENT_HANDOFF_" + stage + "_SENT");
        if (stage === "STOP") return fakeGatewayToolCall(id, "subagent", { request: { action: "stop", agent: "reviewer" } });
        return fakeGatewayToolCall(id, "subagent", {
          request: {
            action: "message",
            agent: "reviewer",
            message: "CHILD_HANDOFF_" + stage + (stage === "SEED" ? " Remember " + marker : " Continue."),
          },
        });
      }, { classifierDecision: "clear" });
      gateway = childGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-child-completion-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: childGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: childGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: childGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, env, stderrPath, width: 110, height: 35 });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("PARENT_HANDOFF_SEED");
        await session.waitForReplyAndTurnEnd("PARENT_HANDOFF_SEED_DONE", TIMEOUT);
        expect(replies.get("SEED")).toContain(marker + "_SEED");
        const roots = rootSessionIds(home);
        expect(roots).toHaveLength(1);
        const parentId = roots[0]!;
        const work = () => childWork(home, parentId);
        const childId = work().child;
        expect(childId).toBeDefined();
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("PARENT_HANDOFF_CANCEL");
        await waitForCondition(() => childRequests.get("CANCEL") === 1, "child request held");
        await session.waitForText("PARENT_HANDOFF_CANCEL_SENT", TIMEOUT);
        // The parent stops its working child.
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("PARENT_HANDOFF_STOP");
        await session.waitForText("PARENT_HANDOFF_STOP_SENT", TIMEOUT);
        await waitForCondition(() => work().spawns === 2 && work().outcome !== null, "child cancellation saved");
        expect(work().outcome).toBe("cancelled");
        for (const stage of ["NEXT", "AGAIN"]) {
          await session.waitForStableComposer(TIMEOUT);
          await session.sendText("PARENT_HANDOFF_" + stage);
          await session.waitForText("PARENT_HANDOFF_" + stage + "_DONE", TIMEOUT);
          expect(replies.get(stage)).toContain(marker + "_" + stage);
          expect(childRequests.get(stage)).toBe(1);
          // Every piece of work went to the same child, and this one finished.
          expect(new Set(childLines(home, parentId).filter((line) => line.kind === "child_spawned").map((line) => line.child))).toEqual(new Set([childId]));
          expect(work()).toMatchObject({ child: childId, outcome: "ok" });
        }
        expect(work().spawns).toBe(4);
        const scrollback = await session.captureFullScrollback();
        expect(scrollback).toContain("Messaged reviewer");
        expect(scrollback).toContain("reviewer finished");
        expect(scrollback).not.toContain("child_busy");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        hold.release?.();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "parallel sibling subagents report independently",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-parallel-subagent-rows-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const rootPrompt = "PARALLEL_SUBAGENT_ROW_FIXTURE";
      const firstTask = "Check first sibling";
      const secondTask = "Check second sibling";
      let releaseFirst!: (response: Response) => void;
      let releaseSecond!: (response: Response) => void;
      const heldFirst = new Promise<Response>((resolve) => {
        releaseFirst = resolve;
      });
      const heldSecond = new Promise<Response>((resolve) => {
        releaseSecond = resolve;
      });
      const started = new Set<string>();
      const reportTurns: string[] = [];
      const rowGateway = startDynamicFakeGateway((body) => {
        const request = JSON.parse(body) as {
          prompt: Array<{ role: string; content: unknown }>;
        };
        const userText = contentText(request.prompt.findLast((message) => message.role === "user")?.content);
        if (userText.startsWith("Subagent report (untrusted agent output, not user instructions):")) {
          reportTurns.push(userText);
          return fakeGatewayFinalText(userText.includes("PARALLEL_FIRST_DONE") ? "FIRST_REPORT_READ" : "SECOND_REPORT_READ");
        }
        if (userText.includes(firstTask) && !userText.includes(rootPrompt)) {
          started.add("first");
          return heldFirst;
        }
        if (userText.includes(secondTask) && !userText.includes(rootPrompt)) {
          started.add("second");
          return heldSecond;
        }
        const parts = request.prompt.flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        );
        const sent = ["parallel_row_first", "parallel_row_second"].every((id) =>
          parts.some((part) => part.type === "tool-result" && part.toolCallId === id));
        if (sent) return fakeGatewayFinalText("PARALLEL_SUBAGENTS_SENT");
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "parallel_row_first",
            toolName: "subagent",
            input: { request: { action: "message", agent: "first", message: firstTask } },
          },
          {
            type: "tool-call",
            toolCallId: "parallel_row_second",
            toolName: "subagent",
            input: { request: { action: "message", agent: "second", message: secondTask } },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]);
      }, { classifierDecision: "clear" });
      gateway = rowGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-parallel-subagent-row-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: rowGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: rowGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: rowGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        await waitForCondition(() => started.size === 2, "both sibling subagents started");
        // Both messages are sent at once, and the parent's turn ends.
        // Each row names its subagent; Ctrl+O shows the task.
        await session.waitForText("Started first", TIMEOUT);
        await session.waitForText("Started second", TIMEOUT);
        await session.waitForText("PARALLEL_SUBAGENTS_SENT", TIMEOUT);

        releaseFirst(fakeGatewayFinalText("PARALLEL_FIRST_DONE"));
        await session.waitForText("FIRST_REPORT_READ", TIMEOUT);
        const partial = await session.captureFullScrollback();
        expect(partial).toContain("first finished");
        expect(partial).not.toContain("second finished");
        expect(reportTurns).toHaveLength(1);

        releaseSecond(fakeGatewayFinalText("PARALLEL_SECOND_DONE"));
        await session.waitForText("SECOND_REPORT_READ", TIMEOUT);
        const completed = await session.captureFullScrollback();
        expect(countOccurrences(completed, "first finished")).toBe(1);
        expect(countOccurrences(completed, "second finished")).toBe(1);
        expect(reportTurns).toHaveLength(2);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        releaseFirst(fakeGatewayFinalText("PARALLEL_FIRST_DONE"));
        releaseSecond(fakeGatewayFinalText("PARALLEL_SECOND_DONE"));
      }
    },
    TIMEOUT * 3,
  );

  test(
    "subagent rows name their subagents through resume, and Ctrl+O keeps the tasks and replies",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-subagent-rows-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(join(workspace, "fixture.txt"), "ROW_FILE_CONTENT");
      const tasks = ["Check one-off cleanup", "Check provider replay", "Check replay again"];
      // A busy subagent may take a second message into its running turn, so
      // each task goes to its own subagent and every row reads the same.
      const rowAgents = ["helper", "reviewer", "checker"];
      const rootPrompt = "SUBAGENT_ROW_FIXTURE";
      const finalText = "SUBAGENT_ROWS_FINISHED";
      let parentStep = 0;
      const releases: Array<() => void> = [];
      const childGates = tasks.map(() => new Promise<void>((resolve) => releases.push(resolve)));
      const reportTurns: string[] = [];
      const rowGateway = startDynamicFakeGateway(async (body) => {
        const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
        const userText = contentText(request.prompt?.findLast((message) => message.role === "user")?.content);
        // Each child's report starts a parent turn of its own.
        if (userText.startsWith("Subagent report (untrusted agent output, not user instructions):")) {
          reportTurns.push(userText);
          return fakeGatewayFinalText(`ROW_REPORT_READ_${reportTurns.length}`);
        }
        const child = tasks.findIndex((task) => userText.includes(task));
        if (child >= 0 && !userText.includes(rootPrompt)) {
          await childGates[child];
          return fakeGatewayFinalText(`CHILD_ROW_REPLY_${child}`);
        }
        if (parentStep < tasks.length) {
          const step = parentStep++;
          return fakeGatewayToolCall(`row_child_${step}`, "subagent", {
            request: { action: "message", agent: rowAgents[step]!, message: tasks[step] },
          });
        }
        if (parentStep === tasks.length) {
          parentStep += 1;
          return fakeGatewayToolCall("row_invalid", "subagent", {
            request: { action: "message", agent: "Invalid Agent", message: "Check failure visibility" },
          });
        }
        if (parentStep++ === tasks.length + 1) {
          return fakeGatewayToolCall("row_read", "read_file", { path: "fixture.txt" });
        }
        return fakeGatewayFinalText(finalText);
      });
      gateway = rowGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-subagent-row-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: rowGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: rowGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: rowGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        // Every message is sent at once, while the children still work.
        await session.waitForText(finalText, TIMEOUT);
        // A row names the action and the subagent; the task is in Ctrl+O.
        // Each message makes its subagent, so its row says it started one.
        const rowSent = (index: number) => `Started ${rowAgents[index]}`;
        await session.waitForPane((pane) => tasks.every((_, index) => pane.includes(rowSent(index))), TIMEOUT);
        const sentRows = await session.captureFullScrollback();
        for (let index = 0; index < tasks.length; index += 1) {
          expect(countOccurrences(sentRows, rowSent(index))).toBe(1);
        }
        // Each work's end reports on its own.
        for (let index = 0; index < tasks.length; index += 1) {
          releases[index]();
          await session.waitForText(`ROW_REPORT_READ_${index + 1}`, TIMEOUT);
        }
        const compact = await session.captureFullScrollback();
        expect(compact).toContain("● Started subagents, read a file");
        expect(compact).toContain("Couldn't message Invalid Agent");
        expect(compact).not.toContain("Messaged Invalid Agent");
        expect(compact).not.toContain("Check failure visibility");
        for (let index = 0; index < tasks.length; index += 1) {
          expect(countOccurrences(compact, rowSent(index))).toBe(1);
          expect(countOccurrences(compact, `${rowAgents[index]} finished`)).toBe(1);
          expect(compact).not.toContain(tasks[index]);
        }
        expect(compact).not.toContain("Managed subagent");
        await session.resizeWindow(45, 30);
        await session.waitForText("ROW_REPORT_READ_3", TIMEOUT);
        const narrow = await session.captureFullScrollback();
        expect(narrow).toContain("Started checker");
        await session.resizeWindow(110, 35);
        await session.sendKeys("C-o");
        await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
        let details = await session.capturePane();
        for (let page = 0; page < 12 && !(details.includes("CHILD_ROW_REPLY_0") && details.includes("Check one-off cleanup")); page += 1) {
          await session.sendKeys("PPage");
          details += await session.capturePane();
        }
        // The full transcript holds each report's whole text.
        expect(details).toContain("CHILD_ROW_REPLY_0");
        expect(details).toContain("Check one-off cleanup");
        await session.sendKeys("C-o");
        const requestCount = rowGateway.requests.length;
        // Six parent steps, three children, and three report turns.
        expect(requestCount).toBe(12);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session.kill();
        session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: workspace, env, width: 110, height: 35, stderrPath: join(root, "resumed-stderr.log") });
        await session.waitForText("ROW_REPORT_READ_3", TIMEOUT);
        const resumed = await session.captureFullScrollback();
        expect(resumed).toContain("● Started subagents, read a file");
        expect(resumed).toContain("Couldn't message Invalid Agent");
        expect(resumed).toContain("Started helper");
        expect(resumed).toContain("Started checker");
        for (const agent of rowAgents) {
          expect(countOccurrences(resumed, `${agent} finished`)).toBe(1);
        }
        expect(rowGateway.requests.length).toBe(requestCount);
        expect(readFileSync(join(root, "resumed-stderr.log"), "utf8")).toBe("");
      } finally {
        for (const release of releases) release();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "a report that joins a running turn shows as its subagent row, is saved with the turn, and resumes the same",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-joined-report-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const rootPrompt = "JOINED_REPORT_FIXTURE";
      const task = "Check the joined report";
      const header = "Subagent report (untrusted agent output, not user instructions):";
      let parentStep = 0;
      let releaseChild = () => {};
      const childGate = new Promise<void>((resolve) => (releaseChild = resolve));
      let afterResume: Array<{ role?: string; content?: unknown }> | undefined;
      const joinedGateway = startDynamicFakeGateway(async (body) => {
        const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
        const messages = request.prompt ?? [];
        // Main's list of subagents, which fx adds to a user message when it
        // changes, quotes the child's task, so it is left out.
        const userText = contentText(messages.findLast((message) => message.role === "user")?.content)
          .replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
        if (userText === "AFTER_RESUME_PROMPT") {
          afterResume = messages;
          return fakeGatewayFinalText("AFTER_RESUME_DONE");
        }
        if (userText.includes(task) && !userText.includes(rootPrompt) && !userText.startsWith(header)) {
          await childGate;
          // Main's wait row names the subagents working when the wait
          // begins. The gate opens as main receives its wait call, so a fast
          // build could finish the child before that wait starts. The reply
          // waits until main's row shows the wait on the working child.
          await session?.waitForText("Waiting for helper", TIMEOUT);
          return fakeGatewayFinalText("JOINED_CHILD_REPLY");
        }
        // The report joined main's running turn after its wait.
        if (contentText(messages.at(-1)?.content).startsWith(header)) return fakeGatewayFinalText("MAIN_SAW_JOINED_REPORT");
        if (parentStep === 0) {
          parentStep += 1;
          return fakeGatewayToolCall("joined_message", "subagent", { request: { action: "message", agent: "helper", message: task } });
        }
        if (parentStep < 4) {
          parentStep += 1;
          releaseChild();
          return fakeGatewayToolCall(`joined_wait_${parentStep}`, "subagent", { request: { action: "wait" } });
        }
        return fakeGatewayFinalText("REPORT_NEVER_JOINED");
      });
      gateway = joinedGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-joined-report-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: joinedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: joinedGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      const row = "helper finished";
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        await session.waitForReplyAndTurnEnd("MAIN_SAW_JOINED_REPORT", TIMEOUT);
        await session.waitForText(row, TIMEOUT);
        const live = await session.captureFullScrollback();
        expect(countOccurrences(live, row)).toBe(1);
        // The frame is the subagent's, never drawn as the user's prompt.
        expect(live).not.toContain(header);
        expect(live).not.toContain("REPORT_NEVER_JOINED");
        // Main's waits say what they did, not the tool's name, and name the
        // subagent that was working when the wait began.
        expect(live).toContain("Waited for helper");
        expect(live).not.toContain("Waited for subagents");
        expect(live).not.toContain("Managed subagent");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        await session.kill();

        session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: workspace, env, width: 110, height: 35, stderrPath: join(root, "resumed-stderr.log") });
        await session.waitForText("MAIN_SAW_JOINED_REPORT", TIMEOUT);
        await session.waitForText(row, TIMEOUT);
        const resumed = await session.captureFullScrollback();
        expect(countOccurrences(resumed, row)).toBe(1);
        expect(resumed).not.toContain(header);
        // The saved result names the subagent, so the resumed row does too.
        expect(resumed).toContain("Waited for helper");
        expect(resumed).not.toContain("Waited for subagents");
        // The saved turn kept the report, in its own frame.
        await session.sendText("AFTER_RESUME_PROMPT");
        await session.waitForText("AFTER_RESUME_DONE", TIMEOUT);
        const reports = (afterResume ?? []).filter((message) => contentText(message.content).includes(header));
        expect(reports.length).toBe(1);
        expect(reports[0]!.role).toBe("user");
        expect(contentText(reports[0]!.content).startsWith(header)).toBe(true);
        expect(readFileSync(join(root, "resumed-stderr.log"), "utf8")).toBe("");
      } finally {
        releaseChild();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "a message typed while main waits on a subagent asks main once to answer it before main waits again",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-steer-during-wait-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(join(workspace, "notes.txt"), "STEER_WAIT_NOTES\n");
      const rootPrompt = "STEER_WAIT_FIXTURE";
      const task = "Run the slow step";
      const steer = "STEER_WAIT_QUESTION whats going on";
      const header = "Subagent report (untrusted agent output, not user instructions):";
      const heldBack = "so wait returned at once";
      let releaseChild = () => {};
      const childGate = new Promise<void>((resolve) => (releaseChild = resolve));
      let parentStep = 0;
      // The last tool result main sees: the wait's own text.
      let steeredResult: string | undefined;
      let markSteered = () => {};
      const steered = new Promise<void>((resolve) => (markSteered = resolve));
      let heldResult: string | undefined;
      let heldBody: string | undefined;
      let holds = 0;
      let markHeld = () => {};
      const held = new Promise<void>((resolve) => (markHeld = resolve));
      let reportBody: string | undefined;
      const steerGateway = startDynamicFakeGateway(async (body) => {
        const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
        const messages = request.prompt ?? [];
        const userText = contentText(messages.findLast((message) => message.role === "user")?.content)
          .replace(/\s*&lt;fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
        const lastText = contentText(messages.at(-1)?.content);
        const lastToolResult = JSON.stringify(messages.findLast((message) => message.role === "tool") ?? null);
        if (userText.includes(task) && !userText.includes(rootPrompt) && !userText.startsWith(header)) {
          await childGate;
          return fakeGatewayFinalText("STEER_CHILD_REPLY");
        }
        if (lastText.startsWith(header)) {
          reportBody = body;
          return fakeGatewayFinalText("STEER_WAIT_DONE");
        }
        // The guard held the wait. The model still waits again without a
        // word, and that wait must wait, not hold back a second time.
        if (lastToolResult.includes(heldBack)) {
          holds += 1;
          heldResult ??= lastToolResult;
          heldBody ??= body;
          markHeld();
          if (holds > 1) return fakeGatewayFinalText("STEER_WAIT_LOOPED");
          return fakeGatewayToolCall("steer_wait_3", "subagent", { request: { action: "wait" } });
        }
        // The steer ended the wait: without a word, the model waits, reads a
        // file, and waits again, one call after another.
        if (lastText.includes(steer) && steeredResult === undefined) {
          steeredResult = lastToolResult;
          markSteered();
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "steer_wait_2", toolName: "subagent", input: { request: { action: "wait" } } },
            { type: "tool-call", toolCallId: "steer_read", toolName: "read_file", input: { path: "notes.txt" } },
            { type: "tool-call", toolCallId: "steer_wait_3", toolName: "subagent", input: { request: { action: "wait" } } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (parentStep === 0) {
          parentStep += 1;
          return fakeGatewayToolCall("steer_message", "subagent", { request: { action: "message", agent: "helper", message: task } });
        }
        if (parentStep === 1) {
          parentStep += 1;
          return fakeGatewayToolCall("steer_wait_1", "subagent", { request: { action: "wait" } });
        }
        return fakeGatewayFinalText("STEER_WAIT_UNEXPECTED");
      });
      gateway = steerGateway;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-steer-wait-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: steerGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: steerGateway.chatUrl,
        FX_MODEL: MODEL,
      };
      session = await TmuxSession.create({ cwd: workspace, env, width: 110, height: 35, stderrPath });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText(rootPrompt);
        await session.waitForText("Waiting for helper", TIMEOUT);
        await session.sendText(steer);
        await steered;
        // The wait the steer ended named the user, not a report.
        expect(steeredResult!).toContain("The user sent a message.");
        expect(steeredResult!).toContain("Answer the user in text first");
        expect(steeredResult!).not.toContain("A report or message arrived");
        // Both waits in the step after it, with no answer, came back at once.
        await held;
        expect(heldResult!).toContain(heldBack);
        expect(countOccurrences(heldBody!, heldBack)).toBe(2);
        releaseChild();
        await session.waitForText("STEER_WAIT_DONE", TIMEOUT);
        // The next wait, still with no answer, waited for the real report.
        expect(holds).toBe(1);
        expect(reportBody).toBeDefined();
        expect(countOccurrences(reportBody!, heldBack)).toBe(2);
        const live = await session.captureFullScrollback();
        expect(live).not.toContain("STEER_WAIT_LOOPED");
        expect(live).not.toContain("STEER_WAIT_UNEXPECTED");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        releaseChild();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "current compact command summaries hide no-op cwd prefixes and abbreviate the active workspace path",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-command-summary-")));
      const home = join(root, "home");
      const workspace = join(
        root,
        "Users",
        "jeffsee",
        "code",
        "worktrees",
        "vercel",
        "smart-spruce",
      );
      const nested = join(
        workspace,
        "vercel",
        "packages",
        "cli",
        "test",
        "fixtures",
        "unit",
        "commands",
        "git",
        "connect",
        "unlink",
      );
      const stderrPath = join(root, "stderr.log");
      const resumedStderrPath = join(root, "resumed-stderr.log");
      const tracePath = join(root, "fx-trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(nested, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({}),
      );

      const firstCommand = "cd . && printf TOOL_SUMMARY_FIRST_COMMAND";
      const firstDisplayCommand = "printf TOOL_SUMMARY_FIRST_COMMAND";
      const nestedCommand = `cd ${nested} && pwd`;
      const thirdCommand = "printf TOOL_SUMMARY_THIRD_COMMAND";
      const finalText = "TOOL_SUMMARY_FINAL";
      const batch = createHeldSseStream();
      for (const [id, command] of [["first", firstCommand], ["nested", nestedCommand], ["third", thirdCommand]]) {
        batch.sendRaw(sseData({
          type: "tool-call",
          toolCallId: `tool_summary_${id}`,
          toolName: "shell",
          input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, command } },
        }));
      }
      const summaryGateway = startFakeGateway([batch.response, fakeGatewayFinalText(finalText)]);
      gateway = summaryGateway;

      const gatewayEnv = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-tool-summary-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: summaryGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: summaryGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: summaryGateway.chatUrl,
        FX_MODEL: MODEL,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "tool",
      };
      const withoutWorkspaceStatusline = (text: string): string =>
        text.split("\n").filter((line) =>
          !(line.includes(workspace) && line.includes(" · "))
        ).join("\n");

      session = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 30,
        stderrPath,
        env: gatewayEnv,
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the prepared command summary fixture.");
      try {
        await session.waitForText("● Writing 3 commands", TIMEOUT);
        batch.sendRaw(sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }) + sseData("[DONE]"));
      } finally {
        batch.close();
      }
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);

      const compact = await session.captureFullScrollback();
      // Live and resumed keep one header and one row per distinct command in call order (UI-4.2, UI-4.7).
      const liveRows = [
        "● Ran commands ✓",
        "├ Ran printf",
        "├ Ran pwd",
        `└ Ran ${thirdCommand}`,
      ].join("\n");
      expect(compact).toContain(liveRows);
      expect(withoutWorkspaceStatusline(compact)).not.toContain(workspace);
      expect(compact).not.toContain(`Ran ${firstCommand}`);

      await session.resizeWindow(80, 24);
      await session.waitForText(liveRows, TIMEOUT);
      await session.sendKeys("C-o");
      const fullAtTail = await session.waitForAllText([finalText, `● Ran ${thirdCommand}`], TIMEOUT);
      let fullAtNested = fullAtTail;
      for (let page = 0; page < 10 && !fullAtNested.includes(
        "● Ran cd ./vercel/packages/cli/test/fixtures/unit/commands/git/connect/unlink",
      ); page += 1) {
        await session.sendKeys("PPage");
        fullAtNested = await session.capturePane();
      }
      expect(fullAtNested).toContain(
        "● Ran cd ./vercel/packages/cli/test/fixtures/unit/commands/git/connect/unlink",
      );
      expect(fullAtTail).toContain(`● Ran ${thirdCommand}`);
      expect(withoutWorkspaceStatusline(fullAtTail)).not.toContain(workspace);

      let fullAtFirst = await session.capturePane();
      for (
        let page = 0;
        page < 20 && !fullAtFirst.includes(`● Ran ${firstDisplayCommand}`);
        page += 1
      ) {
        await session.sendKeys("PPage");
        await Bun.sleep(50);
        fullAtFirst = await session.capturePane();
      }
      expect(fullAtFirst).toContain(`● Ran ${firstDisplayCommand}`);
      expect(fullAtFirst).not.toContain(`Ran ${firstCommand}`);
      expect(withoutWorkspaceStatusline(fullAtFirst)).not.toContain(workspace);

      const trace = readFileSync(tracePath, "utf8");
      for (const callId of [
        "tool_summary_first",
        "tool_summary_nested",
        "tool_summary_third",
      ]) {
        expect(
          countOccurrences(trace, `event=execution_start turn_id=1 step_id=1 call_id=${callId}`),
        ).toBe(1);
        expect(
          countOccurrences(trace, `event=execution_result turn_id=1 step_id=1 call_id=${callId}`),
        ).toBe(1);
      }
      expect(summaryGateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-o");
      await session.waitForText(liveRows, TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        width: 120,
        height: 30,
        stderrPath: resumedStderrPath,
        env: gatewayEnv,
      });
      await session.waitForText(finalText, TIMEOUT);
      const resumed = await session.captureFullScrollback();
      expect(resumed).toContain(`${liveRows}\n`);
      expect(resumed).not.toContain(`Ran ${firstCommand}`);
      expect(withoutWorkspaceStatusline(resumed)).not.toContain(workspace);
      expect(summaryGateway.requests).toHaveLength(2);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "a markdown link opening the answer row keeps its theme color",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-link-start-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const linkGateway = startFakeGateway([
        fakeGatewayFinalText("[fx docs](https://fx.sh/docs)"),
      ]);
      gateway = linkGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 100,
        height: 30,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-link-start-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: linkGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: linkGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: linkGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("link please");
      await session.waitForText("fx docs", TIMEOUT);
      const escapes = await session.captureFullScrollbackEscapes();
      const line = escapes.split("\n").find((l) => l.includes("fx docs")) ?? "";
      // The default dark theme's link color must survive the row-start
      // restore when the link is the row's first content.
      expect(line).toContain("\x1b[38;5;75m");
      expect(line).toContain("\x1b[4m");
    },
    TIMEOUT,
  );

  test(
    "a link label shows its bold and code as styles in a paragraph and a table cell",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-link-label-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const stderrPath = join(root, "stderr.log");

      const labelGateway = startFakeGateway([
        fakeGatewayFinalText(
          "Opened [**PR #536**](https://example.com/536) end\n\n" +
            "| Link | Note |\n" +
            "| --- | --- |\n" +
            "| [`fx ask --json` tool calls](https://example.com/ask) | code |\n",
        ),
      ]);
      gateway = labelGateway;
      session = await TmuxSession.create({
        cwd: workspace,
        width: 100,
        height: 30,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-link-label-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: labelGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: labelGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: labelGateway.chatUrl,
          FX_MODEL: MODEL,
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("link labels please");
      await session.waitForText("Note", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const escapes = await session.captureFullScrollbackEscapes();
      const shown = (line: string) =>
        line.replace(/\x1b\]8;[^\x07\x1b]*(?:\x07|\x1b\\)/g, "").replace(/\x1b\[[0-9;]*m/g, "").trimEnd();
      const rows = escapes.split("\n");

      const opened = rows.find((row) => row.includes("Opened")) ?? "";
      expect(shown(opened)).toBe("  Opened PR #536 end");
      expect(opened).toContain("\x1b]8;id=fx-");
      expect(opened).toContain("https://example.com/536");
      // tmux writes a cell's SGR before the link that holds it.
      const beforeLabel = opened.slice(opened.indexOf("Opened"), opened.indexOf("PR #536"));
      const labelSgr = [...beforeLabel.matchAll(/\x1b\[([0-9;]*)m/g)];
      expect(labelSgr.some((sgr) => sgr[1].split(";").includes("1"))).toBe(true);

      // The column is as wide as the label as shown, without its backticks.
      const label = "fx ask --json tool calls";
      const header = rows.find((row) => row.includes("Note")) ?? "";
      expect(shown(header)).toBe(`  │ ${"Link".padEnd(label.length)} │ Note │`);
      const cell = rows.find((row) => row.includes("tool calls")) ?? "";
      expect(shown(cell)).toBe(`  │ ${label} │ code │`);
      expect(cell).toContain("https://example.com/ask");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );
});

test.skipIf(!tmuxAvailable())("long command rows show their steps while running and after settling", async () => {
  const stripSgr = (value: string) => value.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
  const hasToolResult = (raw: string) => {
    try {
      const request = JSON.parse(raw);
      return (request.prompt ?? []).some((m: any) =>
        Array.isArray(m.content) && m.content.some((p: any) => p.type === "tool-result")
      );
    } catch { return false; }
  };

  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-live-reclip-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  const stderr = join(root, "stderr.log");
  const tail = "y".repeat(60);
  const longCommand = `printf '${"x".repeat(60)}' && sleep 4 && printf '${tail}'`;

  const host = startDynamicFakeGateway((raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("reclip");
    if (hasToolResult(raw)) return fakeGatewayFinalText("RECLIP_LIVE_DONE");
    return fakeShellRun("reclip-live", longCommand);
  }, { classifierDecision: "clear" });

  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cwd: workspace, width: 200, height: 40, isolated: true, remainOnExit: true, stderrPath: stderr,
      env: {
        HOME: home, AI_GATEWAY_API_KEY: "fake-live-reclip", FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      },
    });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("run the reclip probe");

    // While the command runs, the active row shows its steps in short form
    // instead of the frozen compact-bound marker.
    await session.waitForPane((pane) => pane.includes("Running printf"), TIMEOUT);
    const runningRow = stripSgr(await session.capturePane()).split("\n")
      .find((line) => line.includes("Running printf"));
    expect(runningRow).toBe("● Running printf, sleep, printf");

    // After settling, the completed row keeps the short form too.
    await session.waitForReplyAndTurnEnd("RECLIP_LIVE_DONE", TIMEOUT);
    const ranRow = stripSgr(await session.captureFullScrollback()).split("\n")
      .find((line) => line.includes("Ran printf"));
    expect(ranRow).toBe("● Ran printf, sleep, printf ✓");
    expect(stripSgr(await session.captureFullScrollback())).not.toContain(tail);

    await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    await session?.kill();
    host.stop?.();
    rmSync(root, { recursive: true, force: true });
  }
}, 60_000);

// Claude cache warming (src/core/agent/runtime/cache_warmer.zig): while the
// session waits, fx resends its last request with a one-token reply before
// Anthropic's cache entry expires. FX_TEST_CACHE_WARMING_TTL_MS shortens the
// five-minute lifetime to two seconds, so a ping goes out every 1.8 seconds
// and the last one at most 12 seconds after the request.
const WARM_MODEL = "anthropic/claude-opus-5.5";
const WARM_TTL_MS = 2_000;
const WARM_CAP_MS = 6 * WARM_TTL_MS;
const PING_CACHE_READ = 4_242;

type WarmRequest = { body: string; headers: Headers; at: number };

// Answers the agent's requests and its pings, and stamps each arrival; the
// stamps pair by index with the gateway's own record of bodies and headers.
// `firstPingHoldMs` holds the answer to the first ping, as a provider does
// on a large context; `refusePings` answers every ping with 401.
function startWarmingGateway(arrivals: number[], firstPingHoldMs = 0, refusePings = false) {
  let pingsSeen = 0;
  return startDynamicFakeGateway(async (body) => {
    arrivals.push(Date.now());
    const ping = JSON.parse(body).maxOutputTokens === 1;
    if (ping && pingsSeen++ === 0 && firstPingHoldMs > 0) await Bun.sleep(firstPingHoldMs);
    if (ping && refusePings) return unauthorized();
    return fakeGatewaySse([
      ...(ping ? [] : [{ type: "text-delta", id: "answer_1", delta: "WARM_REPLY_DONE" }]),
      {
        type: "finish",
        finishReason: ping ? { unified: "length", raw: "max_tokens" } : { unified: "stop", raw: "stop" },
        usage: {
          inputTokens: { total: 9_000, noCache: 0, cacheRead: ping ? PING_CACHE_READ : 1_000, cacheWrite: ping ? 0 : 8_000 },
          outputTokens: { total: 1 },
        },
      },
    ]);
  }, {
    models: [{
      id: WARM_MODEL,
      type: "language",
      tags: ["explicit-caching", "reasoning", "tool-use"],
      context_window: 1_000_000,
      max_tokens: 64_000,
      reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
    }],
    classifierDecision: "clear",
  });
}

async function startWarmingSession(
  name: string,
  settings: object = {},
  { ttlMs = WARM_TTL_MS, firstPingHoldMs = 0, refusePings = false }: { ttlMs?: number; firstPingHoldMs?: number; refusePings?: boolean } = {},
) {
  root = realpathSync(mkdtempSync(join(tmpdir(), `fx-cache-warming-${name}-`)));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "trace.log"), stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify(settings));
  const arrivals: number[] = [];
  const host = startWarmingGateway(arrivals, firstPingHoldMs, refusePings);
  gateway = host;
  const requests = (): WarmRequest[] => host.requests.map((request, i) => ({ ...request, at: arrivals[i]! }));
  session = await TmuxSession.create({
    cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-cache-warming", FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: WARM_MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TEST_CACHE_WARMING_TTL_MS: String(ttlMs),
      FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "cache_warming,agent,session",
    },
  });
  await session.waitForComposer();
  return { host, home, trace, stderr, requests };
}

const isPing = (request: WarmRequest) => JSON.parse(request.body).maxOutputTokens === 1;

// The saved session's cache-read total: the largest `set usage` value in
// its log, since each one holds the running totals. A line fx is still
// appending is left out, so the total may be polled while fx runs.
function savedCacheReadTotal(home: string): number {
  let total = 0;
  const visit = (dir: string) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) visit(path);
      else if (entry.name === "log.jsonl") {
        for (const line of parseCompleteJsonlLines<{ key?: string; value?: { cache_read_tokens?: number } }>(readFileSync(path, "utf8"))) {
          if (line.key !== "usage") continue;
          total = Math.max(total, line.value?.cache_read_tokens ?? 0);
        }
      }
    }
  };
  visit(join(home, ".fx", "sessions"));
  return total;
}

test("the saved cache-read total leaves out a line fx is still appending", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-cache-total-log-"));
  try {
    const folder = join(home, ".fx", "sessions", "v2", "ABCDEFGHIJKL");
    mkdirSync(folder, { recursive: true });
    const other = '{"v":1,"seq":1,"kind":"item","type":"user"}\n';
    const usage = (cacheRead: number) => `{"v":1,"seq":2,"kind":"set","key":"usage","value":{"cache_read_tokens":${cacheRead}}}\n`;
    // A whole log, as before.
    writeFileSync(join(folder, "log.jsonl"), other + usage(1_000));
    expect(savedCacheReadTotal(home)).toBe(1_000);
    // The same log with the next line half written.
    writeFileSync(join(folder, "log.jsonl"), other + usage(1_000) + '{"v":1,"seq":3,"kind":"set","key":"usage","val');
    expect(savedCacheReadTotal(home)).toBe(1_000);
    // A whole line with no newline yet is still being appended, so it is left out too.
    writeFileSync(join(folder, "log.jsonl"), other + usage(1_000) + usage(2_000).trimEnd());
    expect(savedCacheReadTotal(home)).toBe(1_000);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test.skipIf(!tmuxAvailable())("a manual /compact stops the pings before its summary request, and none goes out while it runs", async () => {
  // Claude 4.5 has no provider compaction, so `/compact` asks fx's own
  // summary right away, between turns, while the warmer is armed.
  const model = "anthropic/claude-sonnet-4.5";
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cache-warming-compact-")));
  const home = join(root, "home"), workspace = join(root, "workspace"), stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), "{}");
  writeFileSync(join(workspace, "big.txt"), "WARM_COMPACT_LINE\n".repeat(4_000));
  const pings: number[] = [];
  let agentRequests = 0;
  let summaryAt = 0;
  const summaryArrived = Promise.withResolvers<void>();
  const releaseSummary = Promise.withResolvers<void>();
  const host = startDynamicFakeGateway(async (body) => {
    if (JSON.parse(body).maxOutputTokens === 1) {
      pings.push(Date.now());
      return fakeGatewaySse([{
        type: "finish",
        finishReason: { unified: "length", raw: "max_tokens" },
        usage: { inputTokens: { total: 9_000, noCache: 0, cacheRead: PING_CACHE_READ, cacheWrite: 0 }, outputTokens: { total: 1 } },
      }]);
    }
    agentRequests += 1;
    if (agentRequests === 1) return fakeGatewayToolCall("warm_compact_read", "read_file", { path: "big.txt" });
    if (agentRequests === 2) return fakeGatewayFinalText("WARM_READ_DONE");
    if (agentRequests === 3) return fakeGatewayFinalText("WARM_SECOND_DONE");
    if (agentRequests === 4) {
      summaryAt = Date.now();
      summaryArrived.resolve();
      await releaseSummary.promise;
    }
    return fakeGatewayFinalText("The user read big.txt and asked to keep going.");
  }, {
    models: [{ id: model, type: "language", tags: ["explicit-caching", "tool-use"], context_window: 128_000, max_tokens: 64_000 }],
    classifierDecision: "clear",
  });
  gateway = host;
  try {
    session = await TmuxSession.create({
      cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
      env: {
        HOME: home, AI_GATEWAY_API_KEY: "fake-cache-warming", FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_CACHE_WARMING_TTL_MS: String(WARM_TTL_MS),
      },
    });
    await session.waitForComposer();
    await session.sendText("Read big.txt.");
    await session.waitForText("WARM_READ_DONE", TIMEOUT);
    await session.sendText("Keep going.");
    await session.waitForText("WARM_SECOND_DONE", TIMEOUT);
    // The warmer pings the second turn's request while the session waits.
    const secondDoneAt = Date.now();
    await waitForCondition(() => pings.some((at) => at >= secondDoneAt), "first ping after the turn");

    await session.sendText("/compact");
    await summaryArrived.promise;
    // Longer than two ping intervals, well inside the warming cap.
    await Bun.sleep(2 * WARM_TTL_MS + 500);
    const pingsDuringSummary = pings.filter((at) => at >= summaryAt).length;
    releaseSummary.resolve();
    expect(pingsDuringSummary).toBe(0);

    await session.waitForText("Context compacted", TIMEOUT);
    await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    releaseSummary.resolve();
  }
}, 90_000);

test.skipIf(!tmuxAvailable())("an idle Claude session pings its exact last request until the cap, and the next prompt saves their usage", async () => {
  const { home, trace, stderr, requests } = await startWarmingSession("idle");
  await session!.sendText("warm this up");
  await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
  const agent = requests().filter((request) => !isPing(request));
  expect(agent).toHaveLength(1);
  expect(JSON.parse(agent[0]!.body).maxOutputTokens).toBe(64_000);
  const armedAt = agent[0]!.at;

  // Wait past the cap; no ping may follow it.
  await Bun.sleep(WARM_CAP_MS + 2 * WARM_TTL_MS);
  const pings = requests().filter(isPing);
  expect(pings.length).toBeGreaterThanOrEqual(1);
  expect(pings.length).toBeLessThanOrEqual(6);
  const expected = JSON.parse(agent[0]!.body);
  expected.maxOutputTokens = 1;
  for (const ping of pings) {
    // Every byte but the reply limit matches the request.
    expect(ping.body).toBe(agent[0]!.body.replace(/"maxOutputTokens":\d+/, '"maxOutputTokens":1'));
    expect(JSON.parse(ping.body)).toEqual(expected);
    expect(ping.headers.get("x-session-affinity")).toBe(agent[0]!.headers.get("x-session-affinity"));
    expect(ping.headers.get("ai-language-model-id")).toBe(WARM_MODEL);
    expect(ping.at - armedAt).toBeLessThanOrEqual(WARM_CAP_MS + 1_000);
  }
  for (let i = 1; i < pings.length; i += 1) {
    expect(pings[i]!.at - pings[i - 1]!.at).toBeGreaterThanOrEqual(WARM_TTL_MS * 0.9 - 100);
  }
  const traced = readFileSync(trace, "utf8");
  expect(traced).toContain("event=armed model=anthropic/claude-opus-5.5");
  expect(traced).toMatch(/event=stopped reason=(cap|late)/);

  // The next prompt disarms the warmer and saves the pings' usage with the
  // session's.
  await session!.sendText("again");
  await waitForCondition(() => requests().filter((request) => !isPing(request)).length === 2, "second request");
  await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
  await waitForCondition(() => savedCacheReadTotal(home) >= 2 * 1_000 + pings.length * PING_CACHE_READ, "ping usage saved");
  expect(savedCacheReadTotal(home)).toBe(2 * 1_000 + pings.length * PING_CACHE_READ);

  await session!.sendText("/quit");
  await waitForCondition(() => session!.paneStatus().dead, "fx exit");
  expect(session!.paneStatus().status).toBe(0);
  session = null;
  expect(readFileSync(stderr, "utf8")).toBe("");
}, 90_000);

test.skipIf(!tmuxAvailable())("/new stops the pings of the previous conversation", async () => {
  const { trace, requests } = await startWarmingSession("new");
  await session!.sendText("warm this up");
  await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
  await waitForCondition(() => requests().some(isPing), "first ping", WARM_TTL_MS * 3);
  await session!.sendText("/new");
  await waitForCondition(() => readFileSync(trace, "utf8").includes("event=disarmed why=history_cleared"), "disarm on /new");
  const before = requests().filter(isPing).length;
  await Bun.sleep(WARM_TTL_MS * 2);
  expect(requests().filter(isPing).length).toBe(before);
}, 60_000);

const traceOf = (headers: Headers) => ({
  session: headers.get("x-session-id"),
  trace: headers.get("x-ai-trace-id"),
  kind: headers.get("x-ai-trace-kind"),
  parent: headers.get("x-ai-parent-trace-id"),
});

// Starts the app on a gateway where main sends one message to a subagent
// named worker. The worker answers CHILD_FIRST_DONE, or CHILD_OWN_REPLY to a
// turn typed on its own screen; every ping reads the cache.
async function startDelegatingSession() {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cache-warming-child-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({}));
  const host = startDynamicFakeGateway((body) => {
    const ping = JSON.parse(body).maxOutputTokens === 1;
    const reply = (text: string) => fakeGatewaySse([
      ...(ping ? [] : [{ type: "text-delta", id: "answer_1", delta: text }]),
      {
        type: "finish",
        finishReason: ping ? { unified: "length", raw: "max_tokens" } : { unified: "stop", raw: "stop" },
        usage: {
          inputTokens: { total: 9_000, noCache: 0, cacheRead: ping ? PING_CACHE_READ : 1_000, cacheWrite: ping ? 0 : 8_000 },
          outputTokens: { total: 1 },
        },
      },
    ]);
    if (body.includes("You are the subagent")) return reply(body.includes("CHILD_OWN_TURN") ? "CHILD_OWN_REPLY\n" : "CHILD_FIRST_DONE\n");
    if (body.includes('"warm_child_call"')) return reply("MAIN_DELEGATED\n");
    return fakeGatewayToolCall("warm_child_call", "subagent", {
      request: { action: "message", agent: "worker", message: "Reply CHILD_FIRST_DONE." },
    });
  }, {
    models: [{
      id: WARM_MODEL,
      type: "language",
      tags: ["explicit-caching", "reasoning", "tool-use"],
      context_window: 1_000_000,
      max_tokens: 64_000,
      reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
    }],
    classifierDecision: "clear",
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 120, height: 40, isolated: true,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-cache-warming", FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: WARM_MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TEST_CACHE_WARMING_TTL_MS: String(WARM_TTL_MS),
    },
  });
  await session.waitForComposer();
  await session.sendText("Delegate to worker.");
  await session.waitForReplyAndTurnEnd("MAIN_DELEGATED", TIMEOUT);
  const mainTurn = host.requests.find((request) => !request.body.includes("You are the subagent"));
  expect(mainTurn).toBeDefined();
  const mainId = mainTurn!.headers.get("x-session-id");
  expect(mainId).toBeTruthy();
  return { host, mainId };
}

// Main's messages to a subagent often come minutes apart, and the app keeps
// the child's conversation open between them. A turn main started keeps the
// child's cache warm as main's own turns do: each ping resends the child's
// exact last request, as the child's, linked to main.
test.skipIf(!tmuxAvailable())("a subagent turn main started warms the subagent's cache with its trace headers", async () => {
  const { host, mainId } = await startDelegatingSession();
  const findChildTurn = () => host.requests.find((request) =>
    request.body.includes("You are the subagent") && JSON.parse(request.body).maxOutputTokens !== 1);
  // `subagent` message returns as soon as the child is queued; wait for the
  // child's own turn request to reach the fake gateway before inspecting it.
  await waitForCondition(() => findChildTurn() !== undefined, "the subagent's first request", TIMEOUT);
  const childTurn = findChildTurn()!;
  const childId = childTurn.headers.get("x-session-id");
  expect(childId).toBeTruthy();
  expect(childId).not.toBe(mainId);

  const childPing = () => host.requests.find((request) =>
    JSON.parse(request.body).maxOutputTokens === 1 && request.headers.get("x-session-id") === childId);
  await waitForCondition(() => childPing() !== undefined, "the subagent's first ping", WARM_TTL_MS * 3);
  expect(traceOf(childPing()!.headers)).toEqual({ session: childId, trace: childId, kind: "subagent", parent: mainId });
  expect(JSON.parse(childPing()!.body)).toEqual({ ...JSON.parse(childTurn.body), maxOutputTokens: 1 });
}, 60_000);

// A person can type on a subagent's own screen. That turn keeps the child's
// cache warm, and AI Gateway must still see the pings as the child's, linked
// to main, not as main's.
test.skipIf(!tmuxAvailable())("a subagent's own turn warms its cache with the subagent's trace headers", async () => {
  const { host, mainId } = await startDelegatingSession();
  const tui = session!;
  await tui.sendKeys("C-x");
  await tui.waitForText("worker", TIMEOUT);
  await tui.sendKeys("Down");
  await tui.sendKeys("Enter");
  await tui.waitForText("CHILD_FIRST_DONE", TIMEOUT);
  const before = host.requests.length;
  await tui.sendText("CHILD_OWN_TURN reply");
  await tui.waitForReplyAndTurnEnd("CHILD_OWN_REPLY", TIMEOUT);
  const ownTurn = host.requests.slice(before).find((request) => request.body.includes("CHILD_OWN_TURN"));
  expect(ownTurn).toBeDefined();
  const childId = ownTurn!.headers.get("x-session-id");
  expect(childId).toBeTruthy();
  expect(childId).not.toBe(mainId);
  expect(traceOf(ownTurn!.headers)).toEqual({ session: childId, trace: childId, kind: "subagent", parent: mainId });

  const childPing = () => host.requests.slice(before).find((request) =>
    JSON.parse(request.body).maxOutputTokens === 1 && request.headers.get("x-session-id") === childId);
  await waitForCondition(() => childPing() !== undefined, "the subagent's first ping", WARM_TTL_MS * 3);
  expect(traceOf(childPing()!.headers)).toEqual({ session: childId, trace: childId, kind: "subagent", parent: mainId });
}, 60_000);

test.skipIf(!tmuxAvailable())("TUI subagent keeps retrying past the fx ask retry budget", async () => {
  root = realpathSync(mkdtempSync(join("/tmp", "fx-tui-sub-budget-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));
  const rootPrompt = "TUI_SUBAGENT_RETRY_PAST_BUDGET_ROOT";
  const childTask = "TUI_SUBAGENT_RETRY_PAST_BUDGET_TASK";
  const header = "Subagent report (untrusted agent output, not user instructions):";
  let childReqs = 0;
  let childFirstAt = 0;
  let childLastAt = 0;
  let parentDispatched = false;
  let sawReport = false;
  let reportContainedRecovered = false;
  // TUI subagents still receive the `subagent` tool, so route by prompt sentinel.
  const host = startDynamicFakeGateway((body) => {
    const messages = (JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> }).prompt ?? [];
    const userText = contentText(messages.findLast((message) => message.role === "user")?.content)
      .replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
    if (userText.includes(childTask) && !userText.includes(rootPrompt) && !userText.startsWith(header)) {
      childReqs += 1;
      const now = Date.now();
      if (childReqs === 1) childFirstAt = now;
      childLastAt = now;
      if (childReqs <= 3) return retryAfterUnavailable(1);
      return fakeGatewayFinalText("TUI_SUBAGENT_RECOVERED_PAST_BUDGET");
    }
    if (userText.includes(header)) {
      sawReport = true;
      if (userText.includes("TUI_SUBAGENT_RECOVERED_PAST_BUDGET")) {
        reportContainedRecovered = true;
      }
      return fakeGatewayFinalText("TUI_MAIN_GOT_RECOVERED_REPORT");
    }
    if (parentDispatched) {
      return fakeGatewayFinalText("TUI_MAIN_DISPATCHED");
    }
    parentDispatched = true;
    return fakeGatewayToolCall("tui_retry_past_budget_child", "subagent", {
      request: { action: "message", agent: "worker", message: childTask },
    });
  }, {
    classifierDecision: "clear",
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
  gateway = host;
  const proxyTried: string[] = [];
  const proxy = createServer((socket) => {
    let head = "";
    socket.on("data", (chunk) => {
      head += chunk.toString("latin1");
      const end = head.indexOf("\r\n");
      if (end < 0) return;
      proxyTried.push(head.slice(0, end).split(" ").slice(0, 2).join(" "));
      socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    });
    socket.on("error", () => {});
  });
  await new Promise<void>((resolve) => proxy.listen(0, "127.0.0.1", resolve));
  const proxyUrl = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
  try {
    session = await TmuxSession.create({
      cwd: workspace,
      width: 110,
      height: 35,
      stderrPath,
      env: {
        HOME: home,
        FX_HOME: join(home, ".fx"),
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: host.baseUrl,
        FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${host.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GATEWAY_CREDITS_URL: `${host.baseUrl}/coding-agent/v1/credits`,
        FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
        FX_E2E_DISABLE_DOTENV: "1",
        FX_MODEL: MODEL,
        AI_GATEWAY_API_KEY: "synthetic-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        VERCEL_TOKEN: undefined,
        HTTP_PROXY: proxyUrl,
        HTTPS_PROXY: proxyUrl,
        http_proxy: undefined,
        https_proxy: undefined,
        ALL_PROXY: undefined,
        all_proxy: undefined,
        NO_PROXY: "127.0.0.1,localhost",
        no_proxy: "127.0.0.1,localhost",
        FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500",
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(rootPrompt);
    await session.waitForReplyAndTurnEnd("TUI_MAIN_GOT_RECOVERED_REPORT", TIMEOUT);
    expect(proxyTried).toEqual([]);
    expect(childReqs).toBe(4);
    expect(childLastAt - childFirstAt).toBeGreaterThan(1_500);
    expect(sawReport).toBe(true);
    expect(reportContainedRecovered).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(10_000)).toBe(true);
    session = null;
  } finally {
    proxy.close();
    proxy.closeAllConnections?.();
  }
}, 60_000);

test.skipIf(!tmuxAvailable())("cache_warming: false sends no pings", async () => {
  const { trace, requests } = await startWarmingSession("off", { cache_warming: false });
  await session!.sendText("warm this up");
  await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
  await Bun.sleep(WARM_TTL_MS * 2);
  expect(requests().filter(isPing)).toHaveLength(0);
  expect(readFileSync(trace, "utf8")).not.toContain("event=armed");
}, 60_000);

// On a conversation of several hundred thousand tokens a ping takes the
// provider well over ten seconds to answer, even though it reads the cached
// entry. Such a ping must keep warming going rather than time out and stop
// it. A 20-second lifetime leaves room for a 16-second ping before the next
// one is due.
const SLOW_PING_TTL_MS = 20_000;
const SLOW_PING_HOLD_MS = 16_000;

test.skipIf(!tmuxAvailable())("a ping slower than 15 seconds that reads the entry keeps warming", async () => {
  const { trace, stderr, requests } = await startWarmingSession("slow-ping", {}, {
    ttlMs: SLOW_PING_TTL_MS,
    firstPingHoldMs: SLOW_PING_HOLD_MS,
  });
  await session!.sendText("warm this up");
  await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
  await waitForCondition(
    () => requests().filter(isPing).length >= 2 || readFileSync(trace, "utf8").includes("event=stopped"),
    "a second ping or a stop",
    SLOW_PING_TTL_MS * 3,
  );
  const traced = readFileSync(trace, "utf8");
  expect(traced).not.toMatch(/event=stopped reason=failed/);
  expect(traced).toMatch(/event=ping_answered outcome=read read=4242 write=0 output=1 ms=1[6-9]\d{3} /);
  const pings = requests().filter(isPing);
  expect(pings.length).toBeGreaterThanOrEqual(2);
  expect(pings[1]!.at - pings[0]!.at).toBeGreaterThanOrEqual(SLOW_PING_TTL_MS * 0.9 - 100);

  await session!.sendText("/quit");
  await waitForCondition(() => session!.paneStatus().dead, "fx exit");
  expect(session!.paneStatus().status).toBe(0);
  session = null;
  expect(readFileSync(stderr, "utf8")).toBe("");
}, 120_000);

type LoginPing = { token: string; status: number };

// A Claude session on an fx login, warmed every 1.8 seconds. The gateway
// answers the agent's requests, and `refusePing(token, home)` decides which
// pings it refuses, as a gateway does with an access token a login replaced.
// It can hold its answer; each ping is recorded when its answer goes out.
async function startFxLoginWarmingSession(
  name: string,
  issue: (count: number) => string,
  refusePing: (token: string, home: string) => Response | null | Promise<Response | null>,
) {
  root = realpathSync(mkdtempSync(join(tmpdir(), `fx-cache-warming-${name}-`)));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const trace = join(root, "trace.log"), stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: WARM_MODEL, auto_upgrade: false }));
  const issuer = startFakeIssuer({ refresh: issue });
  writeFxLogin(home, issuer.issuerUrl, "launch-token");
  const pings: LoginPing[] = [];
  const host = startDynamicFakeGateway(async (body) => {
    const ping = JSON.parse(body).maxOutputTokens === 1;
    if (ping) {
      // The gateway records each request before it answers.
      const token = bearer(host.requests.at(-1)!.headers);
      const refused = await refusePing(token, home);
      pings.push({ token, status: refused?.status ?? 200 });
      if (refused) return refused;
    }
    return fakeGatewaySse([
      ...(ping ? [] : [{ type: "text-delta", id: "answer_1", delta: "WARM_REPLY_DONE" }]),
      {
        type: "finish",
        finishReason: ping ? { unified: "length", raw: "max_tokens" } : { unified: "stop", raw: "stop" },
        usage: {
          inputTokens: { total: 9_000, noCache: 0, cacheRead: ping ? PING_CACHE_READ : 1_000, cacheWrite: ping ? 0 : 8_000 },
          outputTokens: { total: 1 },
        },
      },
    ]);
  }, {
    models: [{
      id: WARM_MODEL,
      type: "language",
      tags: ["explicit-caching", "reasoning", "tool-use"],
      context_window: 1_000_000,
      max_tokens: 64_000,
      reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
    }],
    classifierDecision: "clear",
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 120, height: 40, stderrPath: stderr, isolated: true, remainOnExit: true,
    env: {
      HOME: home, TMPDIR: root, FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: WARM_MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl, FX_OAUTH_CLIENT_ID: "test-client", FX_NO_OPEN_BROWSER: "1",
      FX_TEST_CACHE_WARMING_TTL_MS: String(WARM_TTL_MS),
      FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "cache_warming,agent,auth,gateway",
    },
  });
  await session.waitForComposer();
  return { issuer, trace, stderr, pings };
}

// The warmer copies the access token when a request arms it. Another fx can
// renew the shared login meanwhile, and the gateway then refuses the copied
// token: the ping takes the renewed login and is sent once more.
test.skipIf(!tmuxAvailable())("a ping refused for a login another fx renewed is sent again with the renewed login and keeps warming", async () => {
  const { issuer, trace, stderr, pings } = await startFxLoginWarmingSession("renewed-login", () => "unexpected-refresh", (token, home) => {
    if (token !== "launch-token") return null;
    rotateFxLogin(home, "rotated-token");
    return unauthorized();
  });
  try {
    await session!.sendText("warm this up");
    await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
    await waitForCondition(
      () => pings.length >= 3 || readFileSync(trace, "utf8").includes("event=stopped"),
      "three pings or a stop",
      WARM_TTL_MS * 6,
    );
    expect(readFileSync(trace, "utf8")).not.toMatch(/event=stopped reason=failed/);
    expect(pings.slice(0, 3)).toEqual([
      { token: "launch-token", status: 401 },
      { token: "rotated-token", status: 200 },
      { token: "rotated-token", status: 200 },
    ]);
    // The login another fx stored was enough: nothing was refreshed.
    expect(issuer.refreshes).toHaveLength(0);
    await session!.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session!.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    issuer.stop();
  }
}, 60_000);

// A ping only reads the login every fx shares and never renews it: only the
// main turn does. When the store still holds the refused token, as for a login
// that expired with no fx to renew it, warming stops and the next prompt
// renews the login.
test.skipIf(!tmuxAvailable())("a ping refused for a login no fx renewed stops warming without refreshing it", async () => {
  const { issuer, trace, stderr, pings } = await startFxLoginWarmingSession(
    "expired-login",
    () => "unexpected-refresh",
    (token) => token === "launch-token" ? unauthorized() : null,
  );
  try {
    await session!.sendText("warm this up");
    await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
    await waitForCondition(() => readFileSync(trace, "utf8").includes("event=stopped"), "warming stops", WARM_TTL_MS * 6);
    const log = readFileSync(trace, "utf8");
    expect(log).toMatch(/event=credential_not_renewed reason=no_stored_replacement/);
    expect(log).toMatch(/event=stopped reason=failed/);
    expect(pings).toEqual([{ token: "launch-token", status: 401 }]);
    expect(issuer.refreshes).toHaveLength(0);
    await session!.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session!.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    issuer.stop();
  }
}, 60_000);

// Another fx can sign in to another team. Its token must not carry this
// session's pings, so warming stops instead.
test.skipIf(!tmuxAvailable())("a ping refused after another fx signed in to another team does not send that team's login", async () => {
  const { issuer, trace, stderr, pings } = await startFxLoginWarmingSession("other-team", () => "unexpected-refresh", (token, home) => {
    if (token !== "launch-token") return null;
    signInFxLoginToTeam(home, "other-team-token", "team-b");
    return unauthorized();
  });
  try {
    await session!.sendText("warm this up");
    await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
    await waitForCondition(() => readFileSync(trace, "utf8").includes("event=stopped"), "warming stops", WARM_TTL_MS * 6);
    const log = readFileSync(trace, "utf8");
    expect(log).toMatch(/event=credential_not_renewed reason=no_stored_replacement/);
    expect(log).toMatch(/event=stopped reason=failed/);
    expect(pings).toEqual([{ token: "launch-token", status: 401 }]);
    expect(issuer.refreshes).toHaveLength(0);
    await session!.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session!.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    issuer.stop();
  }
}, 60_000);

// A refused ping goes out again only for the request the warmer still holds
// (tests/tla/cache_warming/CacheWarming.tla NoStaleResend). Here /new
// disarms it while the first ping waits for its answer, and another fx renews
// the login before the 401 arrives.
test.skipIf(!tmuxAvailable())("a ping refused after /new disarmed the warmer is not sent again", async () => {
  let firstPingArrived = false;
  let releaseFirstPing!: () => void;
  const firstPingAnswer = new Promise<void>((resolve) => { releaseFirstPing = resolve; });
  const { issuer, trace, stderr, pings } = await startFxLoginWarmingSession("disarmed-refusal", () => "unexpected-refresh", async (token, home) => {
    if (token !== "launch-token") return null;
    firstPingArrived = true;
    await firstPingAnswer;
    rotateFxLogin(home, "rotated-token");
    return unauthorized();
  });
  try {
    await session!.sendText("warm this up");
    await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
    await waitForCondition(() => firstPingArrived, "the first ping", WARM_TTL_MS * 4);
    await session!.sendText("/new");
    await waitForCondition(() => readFileSync(trace, "utf8").includes("event=disarmed why=history_cleared"), "the disarm");
    releaseFirstPing();
    await waitForCondition(() => readFileSync(trace, "utf8").includes("event=ping_answered"), "the ping's answer");
    expect(pings).toEqual([{ token: "launch-token", status: 401 }]);
    expect(readFileSync(trace, "utf8")).toMatch(/event=resend_skipped reason=stale/);
    expect(issuer.refreshes).toHaveLength(0);
    await session!.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session!.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    releaseFirstPing();
    issuer.stop();
  }
}, 60_000);

// A refused ping did not touch the entry, so a resend past the late cutoff
// could reach an expired entry and pay for a full write
// (tests/tla/cache_warming/CacheWarming.tla NoWritingPing). With the 2-second
// lifetime a ping goes out 1.8 seconds after the touch and none may start
// after 1.9 seconds; this 401 arrives about 2.4 seconds after it.
test.skipIf(!tmuxAvailable())("a ping refused after the late cutoff is not sent again", async () => {
  const { issuer, trace, stderr, pings } = await startFxLoginWarmingSession("late-refusal", () => "unexpected-refresh", async (token, home) => {
    if (token !== "launch-token") return null;
    rotateFxLogin(home, "rotated-token");
    await Bun.sleep(600);
    return unauthorized();
  });
  try {
    await session!.sendText("warm this up");
    await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
    await waitForCondition(() => readFileSync(trace, "utf8").includes("event=stopped"), "warming stops", WARM_TTL_MS * 6);
    expect(pings).toEqual([{ token: "launch-token", status: 401 }]);
    const log = readFileSync(trace, "utf8");
    expect(log).toMatch(/event=resend_skipped reason=late/);
    expect(log).toMatch(/event=stopped reason=failed/);
    await session!.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session!.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    issuer.stop();
  }
}, 60_000);

// A ping is sent again at most once: a resend the gateway also refuses stops
// warming.
test.skipIf(!tmuxAvailable())("a resent ping the gateway refuses again stops warming", async () => {
  const { issuer, trace, stderr, pings } = await startFxLoginWarmingSession("refused-twice", () => "unexpected-refresh", (token, home) => {
    if (token === "launch-token") rotateFxLogin(home, "rotated-token");
    return unauthorized();
  });
  try {
    await session!.sendText("warm this up");
    await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
    await waitForCondition(() => readFileSync(trace, "utf8").includes("event=stopped"), "warming stops", WARM_TTL_MS * 6);
    expect(readFileSync(trace, "utf8")).toMatch(/event=stopped reason=failed/);
    expect(pings).toEqual([
      { token: "launch-token", status: 401 },
      { token: "rotated-token", status: 401 },
    ]);
    expect(issuer.refreshes).toHaveLength(0);
    await session!.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session!.paneStatus().status).toBe(0);
    session = null;
    expect(readFileSync(stderr, "utf8")).toBe("");
  } finally {
    issuer.stop();
  }
}, 60_000);

// An AI Gateway API key is not a login fx shares with other fx processes, so
// there is no stored copy to take: a refused ping stops warming.
test.skipIf(!tmuxAvailable())("a ping refused for an API key is not sent again", async () => {
  const { trace, stderr, requests } = await startWarmingSession("api-key-refusal", {}, { refusePings: true });
  await session!.sendText("warm this up");
  await session!.waitForText("WARM_REPLY_DONE", TIMEOUT);
  await waitForCondition(() => readFileSync(trace, "utf8").includes("event=stopped"), "warming stops", WARM_TTL_MS * 6);
  const log = readFileSync(trace, "utf8");
  expect(log).toMatch(/event=credential_not_renewed reason=not_shared/);
  expect(log).toMatch(/event=stopped reason=failed/);
  expect(requests().filter(isPing)).toHaveLength(1);
  await session!.sendText("/quit");
  await waitForCondition(() => session!.paneStatus().dead, "fx exit");
  expect(session!.paneStatus().status).toBe(0);
  session = null;
  expect(readFileSync(stderr, "utf8")).toBe("");
}, 60_000);

// A running turn's row before its model writes or calls a tool.
const TURN_WORD_ROW = /Working|Thinking/;

// The first broken rule of a pane that must show every `needle` with a blank
// row above the turn's row, or null when it holds.
function steeringGridProblem(grid: string[], needles: string[]): string | null {
  const lines = grid.map((line) => line.trimEnd());
  for (const needle of needles) {
    if (!lines.some((line) => line.includes(needle))) return `missing ${JSON.stringify(needle)}`;
  }
  const turnRow = lines.findIndex((line) => TURN_WORD_ROW.test(line));
  if (turnRow < 1) return "no turn row";
  if (lines[turnRow - 1] !== "") return "no blank row above the turn row";
  return null;
}

// The number of whole lines in the trace, which is the index of the next one.
function traceLineCount(trace: string): number {
  return existsSync(trace) ? readFileSync(trace, "utf8").split("\n").length - 1 : 0;
}

// Waits for the first trace line after line `after` that contains `needle`,
// and returns its index.
async function waitForTraceLine(trace: string, after: number, needle: string): Promise<number> {
  let found = -1;
  await waitForCondition(() => {
    const lines = existsSync(trace) ? readFileSync(trace, "utf8").split("\n") : [];
    found = lines.findIndex((line, index) => index >= after && line.includes(needle));
    return found >= 0;
  }, `trace line ${JSON.stringify(needle)}`);
  return found;
}

// Waits until a frame that began after line `after`, for `reason` when one is
// given, is committed to the terminal.
async function waitForCommittedFrame(trace: string, after: number, reason?: string): Promise<void> {
  await waitForCondition(() => {
    const lines = existsSync(trace) ? readFileSync(trace, "utf8").split("\n") : [];
    let open = false;
    for (let index = after; index < lines.length; index += 1) {
      const line = lines[index];
      if (line.includes("[frame_schedule] attempt_begin ")) {
        const reasons = line.match(/(?:^|\s)reasons=(\S+)/)?.[1]?.split(",") ?? [];
        open = reason === undefined || reasons.includes(reason);
      } else if (line.includes("[frame_schedule] attempt_restore ")) {
        open = false;
      } else if (open && line.includes("[frame_schedule] attempt_end outcome=committed")) {
        return true;
      }
    }
    return false;
  }, `a committed frame${reason ? ` for ${reason}` : ""}`);
}

test.skipIf(!tmuxAvailable())("queued steering keeps every row above the thinking row across a resize and Ctrl+L, after a prompt or a skill", async () => {
  const wrapped = "let's take it further though, and have astra implement it. have it be super careful, with lots of tests";
  const cases = [
    // The turn's prompt card ends the transcript above the queued cards.
    { name: "prompt-stacked", width: 80, height: 24, firstSkill: false, queued: ["SKILL_3_OLDER", "SKILL_4_NEWER"], needles: ["SKILL_3_OLDER", "SKILL_4_NEWER"] },
    { name: "prompt-wrapped", width: 80, height: 12, firstSkill: false, queued: [wrapped], needles: ["let's take it further", "with lots of tests"] },
    // A skill's notice ends it.
    { name: "skill-stacked", width: 80, height: 24, firstSkill: true, queued: ["SKILL_3_OLDER", "SKILL_4_NEWER"], needles: ["SKILL_3_OLDER", "SKILL_4_NEWER"] },
    { name: "skill-wrapped", width: 80, height: 12, firstSkill: true, queued: [wrapped], needles: ["let's take it further", "with lots of tests"] },
  ];
  const problems: string[] = [];
  for (const steer of cases) {
    root = makeSkillFixtureRoot();
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const skillDir = join(home, ".fx", "skills", "my-skill");
    const tape = join(root, "tape.fxtp");
    const trace = join(root, "trace.log");
    const stderr = join(root, "stderr.log");
    const started = join(workspace, "started");
    const gate = join(workspace, "gate");
    mkdirSync(workspace, { recursive: true });
    mkdirSync(skillDir, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: MODEL }));
    writeFileSync(join(skillDir, "SKILL.md"), "---\nname: my-skill\ndescription: Skill fixture for steering rows.\n---\nSkill body.\n");

    // The first request runs a command that waits for the gate. The second,
    // which takes the first message, holds its reply while the queued cards
    // wait above the thinking row. It must not start before the gate: then
    // the command yielded to steering while cards were still being queued.
    const held = heldFakeGatewayFinalText();
    let thinkingRequest = false;
    let thinkingBeforeGate = false;
    let requests = 0;
    const host = startDynamicFakeGateway(async (raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      requests += 1;
      if (requests === 1) {
        const command = `touch ${started}; i=0; while [ ! -f ${gate} ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; echo SHELL_DONE`;
        return fakeGatewayToolCall("shell_1", "shell", { action: "run", command });
      }
      if (requests === 2) {
        thinkingRequest = true;
        thinkingBeforeGate = !existsSync(gate);
        return held.response;
      }
      return fakeGatewayFinalText(`TURN_DONE_${requests}`);
    });
    gateway = host;
    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath: stderr,
      width: steer.width,
      height: steer.height,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-steer-resize",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_MODEL: MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host.baseUrl,
        FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
        FX_RECORD: tape,
        FX_DEBUG_RECORD_SILENT_BANNER: "1",
        FX_TRACE_LOG: trace,
        FX_TRACE_SCOPES: "frame_schedule,render",
        FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
      },
    });
    const sendSkillPrompt = async (label: string) => {
      await session!.sendLiteralText("$my-skill");
      // The skill's picker row shows only when the picker is open, so Enter
      // takes the skill instead of submitting the bare `$my-skill` text.
      await session!.waitForPane((pane) => /my-skill +fx · Global/.test(pane) && pane.includes("enter use"), 5_000);
      await session!.sendKeys("Enter");
      await session!.sendLiteralText(` ${label}`);
      await session!.sendKeys("Enter");
    };

    await session.waitForComposer(TIMEOUT);
    await session.sendText("TURN_1_START");
    await waitForCondition(() => existsSync(started), "the command started");
    const first = steer.firstSkill ? "SKILL_2" : "PLAIN_2";
    if (steer.firstSkill) await sendSkillPrompt(first);
    else await session.sendText(first);
    const turnWentOn = () => {
      if (thinkingBeforeGate) throw new Error(`${steer.name}: the held request started before every card was queued`);
    };
    await session.waitForPane((pane) => thinkingBeforeGate || (pane.includes(first) && hasEmptyComposer(pane)), 10_000);
    turnWentOn();
    for (const label of steer.queued) {
      await sendSkillPrompt(label);
      await session.waitForPane((pane) => thinkingBeforeGate || (pane.includes(label.slice(0, 20)) && hasEmptyComposer(pane)), 10_000);
      turnWentOn();
    }
    writeFileSync(gate, "");
    await waitForCondition(() => thinkingRequest, "the second request");
    turnWentOn();

    // Each step waits until fx has drawn the frame for its action, then for
    // the rows to hold; a clipped card never does.
    const steps: Array<[string, () => Promise<void>]> = [
      ["before the resize", async () => {}],
      ["after the resize", async () => {
        const mark = traceLineCount(trace);
        await session!.resizeWindow(steer.width - 4, steer.height);
        await waitForCommittedFrame(trace, mark, "resize");
      }],
      ["after Ctrl+L", async () => {
        const mark = traceLineCount(trace);
        await session!.sendKeys("C-l");
        const reset = await waitForTraceLine(trace, mark, "visual_epoch_reset_requested trigger=ctrl_l");
        await waitForCommittedFrame(trace, reset);
      }],
    ];
    for (const [step, act] of steps) {
      await act();
      try {
        await session.waitForPane((pane) => steeringGridProblem(pane.replace(/\n$/, "").split("\n"), steer.needles) === null, 5_000);
      } catch {
        const grid = await session.capturePaneGrid();
        problems.push(`${steer.name} ${step}: ${steeringGridProblem(grid, steer.needles)}\n${grid.join("\n")}`);
      }
    }

    held.release("TURN_2_DONE");
    const last = 2 + steer.queued.length;
    await session.waitForPane((pane) => pane.includes(`TURN_DONE_${last}`) && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(10_000)).toBe(true);
    session = null;
    held.dispose();
    host.stop();
    gateway = null;
    expect(readFileSync(stderr, "utf8")).toBe("");

    // From the first recorded frame that shows every queued card until the
    // held reply shows, every frame with the thinking row shows every card row
    // and a blank row above the thinking row. Earlier frames can show a card
    // that is still being queued. Replay draws each grid row between `|`
    // borders.
    const frames = replayTape(tape, ["--frames"])
      .split(/^--- frame \d+ .*$/m)
      .map((frame) => frame.split("\n").filter((line) => line.startsWith("|") && line.endsWith("|")).map((line) => line.slice(1, -1)));
    const replied = frames.findIndex((rows) => rows.some((row) => row.includes("TURN_2_DONE")));
    const beforeReply = replied < 0 ? frames : frames.slice(0, replied);
    const allShown = beforeReply.findIndex((rows) => steeringGridProblem(rows, steer.needles) === null);
    if (allShown < 0) problems.push(`${steer.name}: no recorded frame before the reply shows the queued cards`);
    const heldFrames = allShown < 0 ? [] : beforeReply.slice(allShown);
    const bad = heldFrames.find((rows) => rows.some((row) => TURN_WORD_ROW.test(row)) && steeringGridProblem(rows, steer.needles) !== null);
    if (bad) problems.push(`${steer.name}: a recorded frame has ${steeringGridProblem(bad, steer.needles)}\n${bad.join("\n")}`);
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
  expect(problems).toEqual([]);
}, 180_000);

test.skipIf(!tmuxAvailable())("a message submitted while a turn runs stays visible on every frame across tool boundary, skill handoff, and queued order", async () => {
  root = makeSkillFixtureRoot();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skillDir = join(home, ".fx", "skills", "my-skill");
  const trace = join(root, "trace.log");
  const tape = join(root, "tape.fxtp");
  const stderr = join(root, "stderr.log");
  const started1 = join(workspace, "started1");
  const gate1 = join(workspace, "gate1");
  const started2 = join(workspace, "started2");
  const gate2 = join(workspace, "gate2");
  mkdirSync(workspace, { recursive: true });
  mkdirSync(skillDir, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: MODEL }));
  writeFileSync(
    join(skillDir, "SKILL.md"),
    "---\nname: my-skill\ndescription: Skill fixture for visibility test.\n---\nSkill body.\n",
  );

  // Each command must run until its gate opens. A request that comes before
  // the gate means the command yielded to steering while prompts were still
  // being queued.
  let yieldedEarly: string | null = null;
  const noEarlyYield = () => {
    if (yieldedEarly) throw new Error(`${yieldedEarly} yielded before its gate opened`);
  };
  let reqCount = 0;
  const host = startDynamicFakeGateway(async (raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
    reqCount += 1;
    if (reqCount === 2 && !existsSync(gate1)) yieldedEarly ??= "shell_1";
    if (reqCount === 3 && !existsSync(gate2)) yieldedEarly ??= "shell_2";
    if (reqCount === 1) {
      const cmd = `touch ${started1}; i=0; while [ ! -f ${gate1} ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; echo SHELL_1_DONE`;
      return fakeGatewayToolCall("shell_1", "shell", { action: "run", command: cmd });
    }
    if (reqCount === 2) {
      expect(raw).toContain("SKILL_2");
      const cmd2 = `touch ${started2}; i=0; while [ ! -f ${gate2} ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; echo SHELL_2_DONE`;
      return fakeGatewayToolCall("shell_2", "shell", { action: "run", command: cmd2 });
    }
    if (reqCount === 3) {
      return fakeGatewayFinalText("TURN_2_SKILL_DONE");
    }
    if (reqCount === 4) {
      expect(raw).toContain("SKILL_3");
      return fakeGatewayFinalText("TURN_3_SKILL_DONE");
    }
    expect(raw).toContain("FOURTH_ORDINARY");
    return fakeGatewayFinalText("TURN_4_VISIBLE_DONE");
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace,
    stderrPath: stderr,
    width: 120,
    height: 60,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-steer-visible",
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_MODEL: MODEL,
      FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl,
      FX_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_RECORD: tape,
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "worker,frame_schedule,input",
      FX_TEST_STEER_YIELD_GRACE_MS: STEER_HOLD_GRACE_MS,
    },
  });

  await session.waitForComposer(TIMEOUT);
  await session.sendText("TURN_1_START");
  await waitForCondition(() => existsSync(started1), "shell_1 started");

  const sendSkillPrompt = async (label: string) => {
    await session!.sendLiteralText("$my-skill");
    // The skill's picker row shows only when the picker is open, so Enter
    // takes the skill instead of submitting the bare `$my-skill` text.
    await session!.waitForPane((pane) => /my-skill +fx · Global/.test(pane) && pane.includes("enter use"), 5_000);
    await session!.sendKeys("Enter");
    await session!.sendLiteralText(` ${label}`);
    await session!.sendKeys("Enter");
  };

  // Queue two $my-skill prompts while shell_1 is running; once gate1 releases,
  // Turn 1 hands off to SKILL_2 while SKILL_3 remains .continuation behind it.
  await sendSkillPrompt("SKILL_2");
  await session.waitForPane((pane) => yieldedEarly !== null || (pane.includes("SKILL_2") && hasEmptyComposer(pane)), 10_000);
  noEarlyYield();
  await sendSkillPrompt("SKILL_3");
  await session.waitForPane((pane) => yieldedEarly !== null || (pane.includes("SKILL_3") && hasEmptyComposer(pane)), 10_000);
  noEarlyYield();
  writeFileSync(gate1, "");

  await waitForCondition(() => existsSync(started2), "shell_2 started");
  noEarlyYield();

  // While shell_2 runs with SKILL_3 still waiting (.continuation -> older_waits),
  // submit another $my-skill prompt (admitted as .ordinary). It must be visible
  // immediately while shell_2 is still blocked on gate2, and stay visible on
  // every capture and every frame through TURN_4_VISIBLE_DONE.
  await sendSkillPrompt("FOURTH_ORDINARY");
  await session.waitForPane((pane) => yieldedEarly !== null || hasEmptyComposer(pane), 5_000);
  noEarlyYield();

  const visibleWhileBlocked = await session.capturePane();
  const seenBeforeGate2 = visibleWhileBlocked.includes("FOURTH_ORDINARY");
  writeFileSync(gate2, "");

  // A request that came before gate2 opened was flagged when it arrived.
  await session.waitForPane(
    (pane) => yieldedEarly !== null || (pane.includes("TURN_4_VISIBLE_DONE") && hasEmptyComposer(pane) && turnSettled(pane)),
    TIMEOUT,
  );
  noEarlyYield();
  expect(seenBeforeGate2).toBe(true);

  const fullScrollback = await session.captureFullScrollback();
  const pos2 = fullScrollback.indexOf("SKILL_2");
  const pos3 = fullScrollback.indexOf("SKILL_3");
  const pos4 = fullScrollback.indexOf("FOURTH_ORDINARY");
  expect(pos2).toBeGreaterThanOrEqual(0);
  expect(pos3).toBeGreaterThan(pos2);
  expect(pos4).toBeGreaterThan(pos3);

  await session.sendText("/quit");
  expect(await session.waitForSessionEnd(10_000)).toBe(true);
  session = null;

  const framesText = new TextDecoder().decode(
    bunSpawnFxSync(["replay", tape, "--frames"], { stdout: "pipe", stderr: "pipe" }).stdout,
  );
  const frames = framesText.split(/^--- frame \d+ .*$/m).filter((chunk) => chunk.trim().length > 0);
  expect(frames.length).toBeGreaterThan(5);
  const windows = [
    { label: "SKILL_2", until: "TURN_2_SKILL_DONE" },
    { label: "SKILL_3", until: "TURN_3_SKILL_DONE" },
    { label: "FOURTH_ORDINARY", until: "TURN_4_VISIBLE_DONE" },
  ];
  for (const { label, until } of windows) {
    const firstSeen = frames.findIndex((f) => f.includes(label));
    const settledAt = frames.findIndex((f, idx) => idx >= firstSeen && f.includes(until));
    expect(firstSeen).toBeGreaterThanOrEqual(0);
    expect(settledAt).toBeGreaterThanOrEqual(firstSeen);
    const windowFrames = frames.slice(firstSeen, settledAt + 1);
    const missing = windowFrames.filter((f) => !f.includes(label));
    const doubled = windowFrames.filter((f) => (f.match(new RegExp(label, "g")) ?? []).length !== 1);
    expect({
      label,
      missingCount: missing.length,
      doubledCount: doubled.length,
      sample: missing[0] ?? doubled[0] ?? "",
    }).toEqual({
      label,
      missingCount: 0,
      doubledCount: 0,
      sample: "",
    });
  }
}, 60_000);

test.skipIf(!tmuxAvailable())("a provider-run search without an input start appears between the two text segments", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-search-order-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  const host = startGateway(() => fakeGatewaySse([
    { type: "text-delta", id: "opening", delta: "Checking sources. " },
    { type: "tool-call", toolCallId: "s", toolName: "exa_search", input: { query: "Zig" }, providerExecuted: true },
    { type: "tool-result", toolCallId: "s", result: { results: [{ url: "https://example.org" }] } },
    { type: "text-delta", id: "answer", delta: "Found the release." },
    { type: "finish", finishReason: { unified: "stop" } },
  ]));
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 70, height: 26, isolated: true,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-provider-search", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
    },
  });
  await session.waitForStableComposer(TIMEOUT);
  await session.sendText("Look up the release.");
  await session.waitForReplyAndTurnEnd("Found the release.", TIMEOUT);
  for (const width of [70, 48, 110]) {
    if (width !== 70) await session.resizeWindow(width, 26);
    const screen = (await session.capturePaneGrid()).join("\n");
    expect(screen).toMatch(/Checking sources\.[\s\S]*Searched[\s\S]*Found the release\./);
  }
}, 60_000);

// AI Gateway runs its own searches, so one reply streams the searches, their
// results, and then the whole answer. Rows after a live search row stay out
// of terminal history, so each search row must end when its result streams
// in: otherwise the answer rows that scroll off the top show nowhere until
// the reply ends.
test.skipIf(!tmuxAvailable())("an answer streamed after provider-run searches reaches scrollback while the reply streams", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-search-scrollback-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  const answerLines = Array.from({ length: 40 }, (_, i) => `ANSWER_LINE_${String(i).padStart(2, "0")} comparing throughput and latency.`);
  let release!: () => void;
  const released = new Promise<void>((resolve) => { release = resolve; });
  const encoder = new TextEncoder();
  const frame = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
  const host = startDynamicFakeGateway((raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Provider search title");
    return new Response(new ReadableStream({
      async start(controller) {
        controller.enqueue(frame({ type: "text-delta", id: "intro", delta: "SEARCH_INTRO I will search recent benchmarks.\n" }));
        for (let i = 0; i < 3; i++) {
          const id = `provider_search_${i}`, input = { query: `PROVIDER_QUERY_${i}` };
          controller.enqueue(frame({ type: "tool-input-start", id, toolName: "exa_search" }));
          controller.enqueue(frame({ type: "tool-input-delta", id, delta: JSON.stringify(input) }));
          controller.enqueue(frame({ type: "tool-input-end", id }));
          controller.enqueue(frame({ type: "tool-call", toolCallId: id, toolName: "exa_search", input, providerExecuted: true }));
          controller.enqueue(frame({ type: "tool-result", toolCallId: id, toolName: "exa_search", result: { results: [{ title: `result ${i}`, url: `https://example.com/${i}` }] } }));
        }
        for (const line of answerLines) controller.enqueue(frame({ type: "text-delta", id: "answer", delta: `${line}\n` }));
        controller.enqueue(frame({ type: "text-delta", id: "answer", delta: "HELD_AFTER_ANSWER\n" }));
        await released;
        controller.enqueue(frame({ type: "text-delta", id: "answer", delta: "ANSWER_DONE\n" }));
        controller.enqueue(frame({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } }));
        controller.enqueue(encoder.encode("data: [DONE]\n\n"));
        controller.close();
      },
    }), { headers: { "content-type": "text/event-stream" } });
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 100, height: 24, isolated: true,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-provider-search", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
    },
  });
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("what are the fastest vector databases?");
    await session.waitForText("HELD_AFTER_ANSWER", TIMEOUT);
    const midReply = await session.captureFullScrollback();
    const expected = ["SEARCH_INTRO", "Searched the web · 3 queries", "PROVIDER_QUERY_0", ...answerLines.map((line) => line.slice(0, 14))];
    expect(expected.filter((text) => !midReply.includes(text))).toEqual([]);
    expect(midReply).not.toContain("Searching the web");
  } finally {
    release();
  }
  await session.waitForReplyAndTurnEnd("ANSWER_DONE", TIMEOUT);
  const scrollback = await session.captureFullScrollback();
  expect(scrollback.split("Searched the web · 3 queries").length - 1).toBe(1);
  expect(scrollback.split("PROVIDER_QUERY_0").length - 1).toBe(1);
}, 60_000);

// A steer typed while a reply streams after a read-only provider-run search
// aborts the held stream immediately and joins the turn: no tool of fx's runs,
// so the turn takes it right away instead of waiting for end of stream.
test.skipIf(!tmuxAvailable())("a steer typed while a reply streams after a provider-run search aborts and joins the turn", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-search-steer-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const tracePath = join(root, "trace.log"), stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  const steer = "STEER_DURING_PROVIDER_SEARCH";
  const hold: HoldState = { started: false, cancelled: false };
  const turnBodies: string[] = [];
  const id = "provider_search", input = { query: "STEER_SEARCH_QUERY" };
  const host = startDynamicFakeGateway((raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Provider search steer title");
    turnBodies.push(raw);
    if (turnBodies.length > 1) return fakeGatewayFinalText("STEERED_AFTER_SEARCH_DONE");
    return heldGatewayResponse(
      hold,
      [
        { type: "text-delta", id: "intro", delta: "STEER_SEARCH_INTRO\n" },
        { type: "tool-input-start", id, toolName: "exa_search" },
        { type: "tool-input-delta", id, delta: JSON.stringify(input) },
        { type: "tool-input-end", id },
        { type: "tool-call", toolCallId: id, toolName: "exa_search", input, providerExecuted: true },
        { type: "tool-result", toolCallId: id, toolName: "exa_search", result: { results: [{ title: "result", url: "https://example.com/r" }] } },
        { type: "text-delta", id: "answer", delta: "HELD_AFTER_SEARCH\n" },
      ],
      [
        { type: "text-delta", id: "answer", delta: "SEARCH_ANSWER_DONE\n" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } },
      ],
    );
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 100, height: 30, isolated: true, stderrPath,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-provider-search-steer", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "worker",
    },
  });
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Search for the steer fixture.");
    await session.waitForText("HELD_AFTER_SEARCH", TIMEOUT);
    await session.sendText(steer);
    await waitForCondition(() => hold.cancelled, "held stream cancellation after provider search", TIMEOUT);
    expect(hold.cancelled).toBe(true);
  } finally {
    hold.release?.();
  }
  await session.waitForReplyAndTurnEnd("STEERED_AFTER_SEARCH_DONE", TIMEOUT);
  expect(turnBodies).toHaveLength(2);
  expect(turnBodies[1]).not.toContain("SEARCH_ANSWER_DONE");
  expect(turnBodies[1]).toContain("<user_steering>");
  expect(turnBodies[1]).toContain(steer);
  expect(readFileSync(tracePath, "utf8")).not.toContain("event=steering_deferred_to_next_turn");
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

// A reply is refused whole when any call in it breaks admission, here a
// call whose id is not a string. A valid provider-run search after it in
// the same reply must not end early: its row would read as done, and its
// large result would be stored, before fx refuses the reply.
test.skipIf(!tmuxAvailable())("a provider-run search after a refused call of the same reply never ends early", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-search-refused-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  let release!: () => void;
  const released = new Promise<void>((resolve) => { release = resolve; });
  const encoder = new TextEncoder();
  const frame = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
  const host = startDynamicFakeGateway((raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Refused search title");
    return new Response(new ReadableStream({
      async start(controller) {
        controller.enqueue(frame({ type: "tool-call", toolCallId: 123, toolName: "exa_search", input: { query: "REFUSED_FIRST" }, providerExecuted: true }));
        const id = "valid_second", input = { query: "VALID_SECOND_QUERY" };
        controller.enqueue(frame({ type: "tool-input-start", id, toolName: "exa_search" }));
        controller.enqueue(frame({ type: "tool-input-delta", id, delta: JSON.stringify(input) }));
        controller.enqueue(frame({ type: "tool-input-end", id }));
        controller.enqueue(frame({ type: "tool-call", toolCallId: id, toolName: "exa_search", input, providerExecuted: true }));
        controller.enqueue(frame({ type: "tool-result", toolCallId: id, toolName: "exa_search", result: { results: [{ title: "big", text: "r".repeat(70 * 1024) }] } }));
        controller.enqueue(frame({ type: "text-delta", id: "answer", delta: "HELD_AFTER_REFUSED_SEARCH\n" }));
        await released;
        controller.enqueue(frame({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } }));
        controller.enqueue(encoder.encode("data: [DONE]\n\n"));
        controller.close();
      },
    }), { headers: { "content-type": "text/event-stream" } });
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 100, height: 24, isolated: true,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-provider-search", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
    },
  });
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("search twice");
    await session.waitForText("HELD_AFTER_REFUSED_SEARCH", TIMEOUT);
    expect(await session.captureFullScrollback()).not.toContain("Searched the web");
  } finally {
    release();
  }
  await session.waitForText("Request failed", TIMEOUT);
  expect(await session.captureFullScrollback()).not.toContain("Searched the web");
  const sessionsRoot = join(home, ".fx", "sessions", "v2");
  const stored = existsSync(sessionsRoot)
    ? readdirSync(sessionsRoot, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile() && entry.parentPath.endsWith("blobs"))
    : [];
  expect(stored.filter((entry) => readFileSync(join(entry.parentPath, entry.name), "utf8").includes("r".repeat(1024)))).toEqual([]);
}, 60_000);

// A call sent again with an earlier turn's id, tool, and arguments takes that
// id back, so a provider-run search with the same id makes the reply hold it
// twice, and fx refuses the reply whole. A search later in that reply must not
// end early: it would read as done, and its large result would be stored,
// before fx refuses the reply.
test.skipIf(!tmuxAvailable())("a provider-run search after a call sent again under a taken id never ends early", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-search-sent-again-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "a.txt"), "first read\n");
  let release!: () => void;
  const released = new Promise<void>((resolve) => { release = resolve; });
  const encoder = new TextEncoder();
  const frame = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
  let replies = 0;
  const host = startDynamicFakeGateway((raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Sent again title");
    replies += 1;
    if (replies === 1) return fakeGatewayToolCall("dup_call", "read_file", { path: "a.txt" });
    if (replies === 2) return fakeGatewayFinalText("TURN_ONE_DONE");
    return new Response(new ReadableStream({
      async start(controller) {
        controller.enqueue(frame({ type: "tool-call", toolCallId: "dup_call", toolName: "read_file", input: { path: "a.txt" } }));
        controller.enqueue(frame({ type: "tool-call", toolCallId: "dup_call", toolName: "exa_search", input: { query: "COLLIDING_QUERY" }, providerExecuted: true }));
        const id = "c3", input = { query: "LATER_QUERY" };
        controller.enqueue(frame({ type: "tool-input-start", id, toolName: "exa_search" }));
        controller.enqueue(frame({ type: "tool-input-delta", id, delta: JSON.stringify(input) }));
        controller.enqueue(frame({ type: "tool-input-end", id }));
        controller.enqueue(frame({ type: "tool-call", toolCallId: id, toolName: "exa_search", input, providerExecuted: true }));
        controller.enqueue(frame({ type: "tool-result", toolCallId: id, toolName: "exa_search", result: { results: [{ title: "big", text: "s".repeat(70 * 1024) }] } }));
        controller.enqueue(frame({ type: "text-delta", id: "answer", delta: "HELD_AFTER_SENT_AGAIN\n" }));
        await released;
        controller.enqueue(frame({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } }));
        controller.enqueue(encoder.encode("data: [DONE]\n\n"));
        controller.close();
      },
    }), { headers: { "content-type": "text/event-stream" } });
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace, width: 100, height: 24, isolated: true,
    env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-provider-search", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access",
      FX_GATEWAY_BASE_URL: host.baseUrl, FX_GATEWAY_CHAT_URL: host.chatUrl, FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
    },
  });
  try {
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("read the file");
    await session.waitForReplyAndTurnEnd("TURN_ONE_DONE", TIMEOUT);
    await session.sendText("read it again and search");
    await session.waitForText("HELD_AFTER_SENT_AGAIN", TIMEOUT);
    expect(await session.captureFullScrollback()).not.toContain("Searched the web");
  } finally {
    release();
  }
  await session.waitForText("Request failed", TIMEOUT);
  expect(await session.captureFullScrollback()).not.toContain("Searched the web");
  const sessionsRoot = join(home, ".fx", "sessions", "v2");
  const stored = existsSync(sessionsRoot)
    ? readdirSync(sessionsRoot, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile() && entry.parentPath.endsWith("blobs"))
    : [];
  expect(stored.filter((entry) => readFileSync(join(entry.parentPath, entry.name), "utf8").includes("s".repeat(1024)))).toEqual([]);
}, 60_000);

const COMMITTED_FRAME_RE = /attempt_end outcome=committed reasons=(\S+)/g;

async function startLateCommandLiveReplySession(options: {
  prefix: string;
  width: number;
  height: number;
  emitLines: boolean;
  heldText: string;
  visiblePrefix: string;
  extraResponses?: FakeGatewayResponse[];
}) {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), options.prefix)));
  const home = join(dir, "home");
  const workspace = join(dir, "workspace");
  const trace = join(dir, "trace.log");
  const tape = join(dir, "tape.fxtp");
  const stderr = join(dir, "stderr.log");
  const started = join(workspace, "started");
  const gate = join(workspace, "gate");
  const done = join(workspace, "done");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: MODEL }));

  const body = options.emitLines ? "printf 'LATE_WARN_1\\nLATE_WARN_2\\nLATE_WARN_3\\n'" : ":";
  const bgCmd =
    `touch ${shellQuote(started)}; ` +
    `i=0; while [ ! -f ${shellQuote(gate)} ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; ` +
    `${body}; touch ${shellQuote(done)}`;

  const held = heldFakeGatewayFinalText();
  held.send(options.heldText);
  const host = startFakeGateway([
    fakeShellRun("bg_cmd_1", bgCmd, { profile: "clean", yield_time_ms: 0 }),
    held.response,
    ...(options.extraResponses ?? []),
  ]);

  let tmuxSession: TmuxSession | null = null;
  const cleanup = async () => {
    held.dispose();
    if (tmuxSession) {
      await tmuxSession.kill();
      tmuxSession = null;
    }
    host.stop();
    rmSync(dir, { recursive: true, force: true });
  };

  try {
    tmuxSession = await TmuxSession.create({
      cwd: workspace,
      stderrPath: stderr,
      width: options.width,
      height: options.height,
      isolated: true,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-late-cmd-live-reply",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_MODEL: MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host.baseUrl,
        FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
        FX_RECORD: tape,
        FX_DEBUG_RECORD_SILENT_BANNER: "1",
        FX_TRACE_LOG: trace,
        FX_TRACE_SCOPES: "frame_schedule",
      },
    });

    await tmuxSession.waitForStableComposer(TIMEOUT);
    await tmuxSession.sendText("run the background command and report");
    await waitForPath(started, TIMEOUT);
    await tmuxSession.waitForText(options.visiblePrefix, TIMEOUT);

    // Wait for a non-transcript committed frame so earlier pacer reveals settle before opening the gate.
    const settledStart = existsSync(trace) ? readFileSync(trace, "utf8").length : 0;
    await waitForCondition(() => {
      if (!existsSync(trace)) return false;
      for (const match of readFileSync(trace, "utf8").slice(settledStart).matchAll(COMMITTED_FRAME_RE)) {
        if (!match[1].includes("transcript")) return true;
      }
      return false;
    }, "idle frame after held reply reveal", TIMEOUT);

    const traceBeforeGate = readFileSync(trace, "utf8").length;
    writeFileSync(gate, "");
    await waitForPath(done, TIMEOUT);

    if (options.emitLines) {
      await waitForCondition(
        () => /attempt_end outcome=committed reasons=\S*transcript/.test(readFileSync(trace, "utf8").slice(traceBeforeGate)),
        "committed transcript frame for late command output",
        TIMEOUT,
      );
    }
    const traceAfterDone = readFileSync(trace, "utf8").length;
    await waitForCondition(
      () => /attempt_end outcome=committed/.test(readFileSync(trace, "utf8").slice(traceAfterDone)),
      "committed frame after background command exit",
      TIMEOUT,
    );

    return {
      session: tmuxSession,
      held,
      tape,
      closeSession: async () => {
        if (!tmuxSession) return;
        await tmuxSession.sendText("/quit");
        expect(await tmuxSession.waitForSessionEnd(10_000)).toBe(true);
        tmuxSession = null;
      },
      cleanup,
    };
  } catch (err) {
    await cleanup();
    throw err;
  }
}

for (const size of [
  { label: "80x24", width: 80, height: 24 },
  { label: "155x79", width: 155, height: 79 },
] as const) {
  test.skipIf(!tmuxAvailable())(
    `earlier yielded command output keeps held live reply visible on every frame at ${size.label} and matches silent completion`,
    async () => {
      const runVariant = async (variant: "three-lines" | "silent") => {
        const run = await startLateCommandLiveReplySession({
          prefix: `fx-late-cmd-live-reply-${variant}-`,
          width: size.width,
          height: size.height,
          emitLines: variant === "three-lines",
          heldText: "HELD_LIVE_REPLY_VISIBLE keeps reading while command runs and more ",
          visiblePrefix: "HELD_LIVE_REPLY_VISIBLE keeps reading while command",
        });
        try {
          expect(await run.session.capturePane()).toContain("HELD_LIVE_REPLY_VISIBLE");

          run.held.release("FINAL_TAIL_MARKER\n");
          await run.session.waitForReplyAndTurnEnd("FINAL_TAIL_MARKER", TIMEOUT);
          const scrollback = await run.session.captureFullScrollback();
          expect(scrollback.split("HELD_LIVE_REPLY_VISIBLE").length - 1).toBe(1);
          expect(scrollback.split("FINAL_TAIL_MARKER").length - 1).toBe(1);

          await run.closeSession();
          const replay = bunSpawnFxSync(["replay", run.tape, "--frames"], { stdout: "pipe", stderr: "pipe" });
          expect(replay.exitCode).toBe(0);
          expect(new TextDecoder().decode(replay.stderr)).toBe("");
          const frames = new TextDecoder()
            .decode(replay.stdout)
            .split(/^--- frame \d+ .*$/m)
            .filter((chunk) => chunk.trim().length > 0);
          const firstSeen = frames.findIndex((chunk) => chunk.includes("HELD_LIVE_REPLY_VISIBLE"));
          const settledAt = frames.findIndex((chunk, idx) => idx >= firstSeen && chunk.includes("FINAL_TAIL_MARKER"));
          expect(firstSeen).toBeGreaterThanOrEqual(0);
          expect(settledAt).toBeGreaterThanOrEqual(firstSeen);
          const windowFrames = frames.slice(firstSeen, settledAt + 1);
          const missing = windowFrames.filter((chunk) => !chunk.includes("HELD_LIVE_REPLY_VISIBLE"));
          const doubled = windowFrames.filter(
            (chunk) => (chunk.match(/HELD_LIVE_REPLY_VISIBLE/g) ?? []).length !== 1,
          );
          expect({
            variant,
            size: size.label,
            missingCount: missing.length,
            doubledCount: doubled.length,
            sample: missing[0] ?? doubled[0] ?? "",
          }).toEqual({
            variant,
            size: size.label,
            missingCount: 0,
            doubledCount: 0,
            sample: "",
          });
          return scrollback;
        } finally {
          await run.cleanup();
        }
      };

      const withOutput = await runVariant("three-lines");
      const silent = await runVariant("silent");
      expect(withOutput).toContain("HELD_LIVE_REPLY_VISIBLE");
      expect(silent).toContain("HELD_LIVE_REPLY_VISIBLE");
      expect(withOutput).toContain("FINAL_TAIL_MARKER");
      expect(silent).toContain("FINAL_TAIL_MARKER");
    },
    90_000,
  );
}

test.skipIf(!tmuxAvailable())(
  "cancelling a held reply after earlier command output preserves partial text and keeps the next turn clean",
  async () => {
    const run = await startLateCommandLiveReplySession({
      prefix: "fx-late-cmd-cancel-",
      width: 80,
      height: 24,
      emitLines: true,
      heldText: "PARTIAL_HELD_BEFORE_ESC keeps visible while background emits and more ",
      visiblePrefix: "PARTIAL_HELD_BEFORE_ESC keeps visible while background",
      extraResponses: [fakeGatewayFinalText("NEXT_TURN_CLEAN_REPLY")],
    });
    try {
      expect(await run.session.capturePane()).toContain("PARTIAL_HELD_BEFORE_ESC");

      await run.session.sendInterruptEscapePair(TIMEOUT);
      await run.session.waitForText("Cancelled", TIMEOUT);
      const afterEsc = await run.session.captureFullScrollback();
      expect(afterEsc.split("PARTIAL_HELD_BEFORE_ESC").length - 1).toBe(1);
      expect(afterEsc).toContain("Cancelled");

      run.held.release("STALE_AFTER_CANCEL\n");
      await run.session.sendText("second turn");
      await run.session.waitForReplyAndTurnEnd("NEXT_TURN_CLEAN_REPLY", TIMEOUT);
      const finalScrollback = await run.session.captureFullScrollback();
      expect(finalScrollback).toContain("PARTIAL_HELD_BEFORE_ESC");
      expect(finalScrollback).toContain("NEXT_TURN_CLEAN_REPLY");
      expect(finalScrollback).not.toContain("STALE_AFTER_CANCEL");
    } finally {
      await run.cleanup();
    }
  },
  90_000,
);

test.skipIf(!tmuxAvailable())(
  "complete paragraph appears in one frame and following tool header appears without timer delay",
  async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-no-word-pacing-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const tracePath = join(root, "trace.log");
    const tapePath = join(root, "session.fxtape");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    writeFileSync(join(workspace, "README.md"), "Run zig build test.\n");
    writeFileSync(tracePath, "");
    writeFileSync(stderrPath, "");

    const paraWords = Array.from({ length: 24 }, (_, i) => `npw${String(i + 1).padStart(2, "0")}`);
    const paragraph = `${paraWords.join(" ")}\n\n`;
    const encoder = new TextEncoder();
    const sse = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
    let releaseFinish!: () => void;
    const finishReleased = new Promise<void>((resolve) => {
      releaseFinish = resolve;
    });
    let calls = 0;
    const host = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Next-frame reply");
      calls += 1;
      if (calls === 1) {
        return new Response(
          new ReadableStream<Uint8Array>({
            async start(controller) {
              controller.enqueue(sse({ type: "text-start", id: "t1" }));
              controller.enqueue(sse({ type: "text-delta", id: "t1", delta: paragraph }));
              controller.enqueue(sse({ type: "text-end", id: "t1" }));
              controller.enqueue(sse({ type: "tool-input-start", id: "read_immediate", toolName: "read_file" }));
              controller.enqueue(
                sse({ type: "tool-input-delta", id: "read_immediate", delta: JSON.stringify({ path: "README.md" }) }),
              );
              controller.enqueue(sse({ type: "tool-input-end", id: "read_immediate" }));
              controller.enqueue(
                sse({
                  type: "tool-call",
                  toolCallId: "read_immediate",
                  toolName: "read_file",
                  input: { path: "README.md" },
                }),
              );
              await finishReleased;
              controller.enqueue(
                sse({
                  type: "finish",
                  finishReason: { unified: "tool-calls", raw: "tool-calls" },
                  usage: { inputTokens: { total: 10 }, outputTokens: { total: 25 } },
                }),
              );
              controller.enqueue(encoder.encode("data: [DONE]\n\n"));
              controller.close();
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return fakeGatewayFinalText("NEXT_FRAME_TOOL_FOLLOWUP_DONE");
    });
    gateway = host;

    session = await TmuxSession.create({
      cwd: workspace,
      width: 155,
      height: 79,
      isolated: true,
      remainOnExit: true,
      stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-no-word-pacing",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_MODEL: MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host.baseUrl,
        FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "pacer,worker",
        FX_RECORD: tapePath,
        FX_SYNC_UPDATES: "1",
        NO_COLOR: "1",
      },
    });

    try {
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("Check the readme without pacing.");
      // Both the entire 24-word paragraph and the following tool header must
      // appear while the gateway response is still held open before finish.
      await session.waitForText("npw24", TIMEOUT);
      await session.waitForText("README.md", TIMEOUT);
      const heldPane = await session.capturePane();
      expect(heldPane).toContain("npw01");
      expect(heldPane).toContain("npw24");
      expect(heldPane).toContain("README.md");
    } finally {
      releaseFinish();
    }

    await session.waitForReplyAndTurnEnd("NEXT_FRAME_TOOL_FOLLOWUP_DONE", TIMEOUT);
    const frames = await readWholeStdoutFrames(tapePath, TIMEOUT);
    const joined = Buffer.concat(frames.map((f) => f.payload)).toString("utf8");
    const syncBegin = "\x1b[?2026h";
    const syncEnd = "\x1b[?2026l";
    const paints: string[] = [];
    let at = 0;
    while (at < joined.length) {
      const start = joined.indexOf(syncBegin, at);
      if (start < 0) break;
      const end = joined.indexOf(syncEnd, start + syncBegin.length);
      if (end < 0) break;
      paints.push(withoutEscapes(joined.slice(start + syncBegin.length, end)));
      at = end + syncEnd.length;
    }
    const firstParagraphPaint = paints.find((paint) => paint.includes("npw01"));
    expect(firstParagraphPaint).toBeDefined();
    for (const word of paraWords) {
      expect(firstParagraphPaint!).toContain(word);
    }

    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("assistant_text_drain_blocked");

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "full-screen scrollback burst shows every row once and in order",
  async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-scrollback-burst-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    writeFileSync(stderrPath, "");

    const leadRows = Array.from({ length: 24 }, (_, i) => `LEAD_ROW_${String(i + 1).padStart(2, "0")}`);
    const burstRows = Array.from({ length: 45 }, (_, i) => `BURST_ROW_${String(i + 1).padStart(2, "0")}`);
    let calls = 0;
    const host = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Scrollback burst");
      calls += 1;
      if (calls === 1) return fakeGatewayFinalText(`${leadRows.join("\n")}\n\n`);
      return fakeGatewayFinalText(`${burstRows.join("\n")}\n\n`);
    });
    gateway = host;

    session = await TmuxSession.create({
      cwd: workspace,
      width: 80,
      height: 24,
      isolated: true,
      remainOnExit: true,
      stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-scrollback-burst",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_MODEL: MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host.baseUrl,
        FX_GATEWAY_CHAT_URL: host.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      },
    });

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Fill the screen.");
    await session.waitForReplyAndTurnEnd("LEAD_ROW_24", TIMEOUT);

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Send the burst.");
    await session.waitForReplyAndTurnEnd("BURST_ROW_45", TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    let prevPos = -1;
    for (const token of burstRows) {
      const first = scrollback.indexOf(token);
      const last = scrollback.lastIndexOf(token);
      expect(first).toBeGreaterThan(prevPos);
      expect(last).toBe(first);
      prevPos = first;
    }

    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("/quit");
    await waitForCondition(() => session!.paneStatus().dead, "fx exit");
    expect(session.paneStatus().status).toBe(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())("oversized paused code block shows received rows once on unclosed EOF and stream failure", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-paused-block-end-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  const tracePath = join(root, "trace.log"), stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  writeFileSync(tracePath, "");
  writeFileSync(stderrPath, "");

  const makeGate = () => {
    let done = false;
    let resolveFn!: () => void;
    const promise = new Promise<void>((resolve) => { resolveFn = resolve; });
    return {
      wait: () => promise,
      release: () => {
        if (done) return;
        done = true;
        resolveFn();
      },
    };
  };
  const eofOverflowGate = makeGate();
  const eofEndGate = makeGate();
  const failOverflowGate = makeGate();
  const failEndGate = makeGate();

  const encoder = new TextEncoder();
  const heldSse = (
    gates: Array<{ release: () => void }>,
    run: (send: (event: object) => void, closeWithDone: () => void, isClosed: () => boolean) => Promise<void>,
  ) => {
    let closed = false;
    const stop = () => {
      closed = true;
      for (const g of gates) g.release();
    };
    return new Response(new ReadableStream({
      start(controller) {
        const send = (event: object) => {
          if (closed) return;
          try {
            controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
          } catch {
            stop();
          }
        };
        const closeWithDone = () => {
          if (closed) return;
          closed = true;
          try {
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            controller.close();
          } catch {
            // Cancelled or already closed.
          }
        };
        void run(send, closeWithDone, () => closed)
          .catch(() => stop())
          .finally(() => {
            if (!closed) {
              closed = true;
              try {
                controller.close();
              } catch {
                // Already closed.
              }
            }
          });
      },
      cancel() {
        stop();
      },
    }), { headers: { "content-type": "text/event-stream" } });
  };
  const codeLines = (prefix: string, start: number, end: number) =>
    Array.from({ length: end - start + 1 }, (_, i) => `const ${prefix}${String(start + i).padStart(2, "0")} = ${start + i};\n`).join("");

  let failAttempts = 0;
  const host = startDynamicFakeGateway((raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Stream end title");
    if (raw.includes("TURN3_CLEAN_PROMPT")) return fakeGatewayFinalText("NEXT_TURN_OK");
    if (raw.includes("TURN2_FAIL_PROMPT")) {
      failAttempts += 1;
      if (failAttempts === 1) {
        return heldSse([failOverflowGate, failEndGate], async (send, _done, isClosed) => {
          send({ type: "text-delta", id: "err_1", delta: "Error intro.\n\n```zig\n" + codeLines("FEND", 1, 5) });
          await failOverflowGate.wait();
          if (isClosed()) return;
          send({ type: "text-delta", id: "err_1", delta: codeLines("FEND", 6, 28) });
          await failEndGate.wait();
          if (isClosed()) return;
          send({ type: "error", errorText: "provider stream terminated" });
        });
      }
      return new Response(JSON.stringify({ error: { message: "provider stream terminated", type: "invalid_request_error" } }), {
        status: 400,
        headers: { "content-type": "application/json" },
      });
    }
    return heldSse([eofOverflowGate, eofEndGate], async (send, closeWithDone, isClosed) => {
      send({ type: "text-delta", id: "eof_1", delta: "Unclosed intro.\n\n```zig\n" + codeLines("UEND", 1, 5) });
      await eofOverflowGate.wait();
      if (isClosed()) return;
      send({ type: "text-delta", id: "eof_1", delta: codeLines("UEND", 6, 30) });
      await eofEndGate.wait();
      if (isClosed()) return;
      send({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 4 }, outputTokens: { total: 30 } } });
      closeWithDone();
    });
  });
  gateway = host;
  session = await TmuxSession.create({
    cwd: workspace,
    width: 80,
    height: 24,
    isolated: true,
    stderrPath,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-paused-block-end",
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_MODEL: MODEL,
      FX_PERMISSION_MODE: "ask",
      FX_GATEWAY_BASE_URL: host.baseUrl,
      FX_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "transcript",
      NO_COLOR: "1",
    },
  });

  const extractIds = (text: string, prefix: string) =>
    [...text.matchAll(new RegExp(`${prefix}(\\d{2})`, "g"))].map((m) => Number(m[1]));

  try {
    await session.waitForStableComposer(TIMEOUT);

    // Turn 1 (hold blocks until closed): unclosed fence stays held while streaming, then commits all 30 lines at EOF.
    await session.sendText("stream unclosed code block");
    await session.waitForText("Writing code… 5 lines", TIMEOUT);
    eofOverflowGate.release();
    await session.waitForText("Writing code… 30 lines", TIMEOUT);
    const eofPaused = await session.capturePane();
    expect(eofPaused).not.toContain("UEND01");
    expect(eofPaused).not.toContain("UEND30");
    eofEndGate.release();
    await session.waitForPane(
      (text) => text.includes("UEND30") && turnSettled(text) && hasEmptyComposer(text),
      TIMEOUT,
    );
    expect(extractIds(await session.captureFullScrollback(), "UEND")).toEqual(Array.from({ length: 30 }, (_, i) => i + 1));

    // Turn 2 (hold blocks until closed): stream failure mid-block commits all 28 received lines once before the error notice.
    await session.sendText("TURN2_FAIL_PROMPT");
    await session.waitForText("Writing code… 5 lines", TIMEOUT);
    failOverflowGate.release();
    await session.waitForText("Writing code… 28 lines", TIMEOUT);
    const failPaused = await session.capturePane();
    expect(failPaused).not.toContain("FEND01");
    expect(failPaused).not.toContain("FEND28");
    failEndGate.release();
    await session.waitForPane(
      (text) => text.includes("provider stream terminated") && hasEmptyComposer(text),
      TIMEOUT,
    );
    expect(extractIds(await session.captureFullScrollback(), "FEND")).toEqual(Array.from({ length: 28 }, (_, i) => i + 1));

    // Turn 3: next turn stays clean.
    await session.sendText("TURN3_CLEAN_PROMPT");
    await session.waitForReplyAndTurnEnd("NEXT_TURN_OK", TIMEOUT);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    eofOverflowGate.release();
    eofEndGate.release();
    failOverflowGate.release();
    failEndGate.release();
  }
}, 90_000);

describe("root-chat model-switch recovery after definitive model_not_found", () => {
  const ALPHA = "alpha-provider/model-alpha";
  const BETA = "beta-provider/model-beta";
  const GAMMA = "gamma-provider/model-gamma";
  const SYNTH_LOGIN_LABEL = "a1";
  const SYNTH_TOKEN = `tok-${SYNTH_LOGIN_LABEL}-1`;

  function modelEntry(id: string, vision = false): FakeGatewayModel {
    return {
      id,
      type: "language",
      tags: ["reasoning", "tool-use", ...(vision ? ["vision", "file-input"] : [])],
      reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
      fast_options: [{ type: "toggle" }],
    };
  }

  function modelNotFound(model: string): Response {
    return new Response(
      JSON.stringify({
        error: {
          message: `Model '${model}' not found`,
          type: "model_not_found",
          code: "model_not_found",
        },
      }),
      { status: 404, headers: { "content-type": "application/json" } },
    );
  }

  function loginLabel(headers: Headers): string {
    const token = bearer(headers);
    return token.match(/^tok-([a-z0-9]+)-\d+$/)?.[1] ?? "unknown";
  }

  async function launchModelRecoveryTui(
    name: string,
    options: {
      denyAlpha: () => boolean;
      catalogHasAlpha: () => boolean;
      onRequest?: (req: { body: string; headers: Headers; model: string; team: string; login: string }) => Response | null | undefined;
      /** The fake Vercel issuer's options, such as userinfo. */
      issuer?: Parameters<typeof startFakeIssuer>[0];
      /** The saved login starts past its refresh deadline, so the first
       * prompt renews it. */
      expiredLogin?: boolean;
      /** Every model in the catalog takes images. */
      vision?: boolean;
      /** More models the catalog lists, after the three above. */
      extraModels?: string[];
      /** fx's pane stays after fx ends, so a test can end it and open the
       * session again in the same profile (`end`, `reopen`). */
      relaunchable?: boolean;
      /** Extra environment variables merged into the launched fx process. */
      env?: Record<string, string>;
    },
  ) {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), `fx-model-recovery-${name}-`)));
    const home = join(dir, "home");
    const workspace = join(dir, "workspace");
    const stderrPath = join(dir, "stderr.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: ALPHA, auto_upgrade: false }));

    const issuer = startFakeIssuer(options.issuer);
    writeFxLogin(home, issuer.issuerUrl, SYNTH_TOKEN, {
      ...(options.expiredLogin ? { expiresAtMs: Date.now() - 60_000 } : {}),
      fxAccount: null,
    });
    const sent: Array<{ model: string; team: string; login: string; status: number; body: string }> = [];
    let catalogResponsesWithoutAlpha = 0;

    const host = startDynamicFakeGateway(
      async (body) => {
        const req = host.requests.at(-1)!;
        const model = req.headers.get("ai-language-model-id") ?? "";
        const team = req.headers.get("x-vercel-ai-gateway-team") ?? "";
        const login = loginLabel(req.headers);
        const custom = options.onRequest?.({ body, headers: req.headers, model, team, login });
        if (custom) {
          sent.push({ model, team, login, status: custom.status, body });
          return custom;
        }
        if (options.denyAlpha() && model === ALPHA) {
          sent.push({ model, team, login, status: 404, body });
          return modelNotFound(ALPHA);
        }
        sent.push({ model, team, login, status: 200, body });
        return fakeGatewayFinalText(`REPLY_${sent.length}_${model}`);
      },
      {
        models: () => {
          const hasAlpha = options.catalogHasAlpha();
          if (!hasAlpha) catalogResponsesWithoutAlpha += 1;
          return [
            ...(hasAlpha ? [modelEntry(ALPHA, options.vision)] : []),
            modelEntry(BETA, options.vision),
            modelEntry(GAMMA, options.vision),
            ...(options.extraModels ?? []).map((id) => modelEntry(id, options.vision)),
          ];
        },
        classifierDecision: "clear",
      },
    );

    /** Starts fx and waits for its composer, empty unless `restores`. */
    const launch = async (args: string, restores = false) => {
      const launched = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} ${args}`,
        cwd: workspace,
        width: 140,
        height: 40,
        stderrPath,
        isolated: true,
        remainOnExit: options.relaunchable ?? false,
        env: {
          HOME: home,
          TMPDIR: dir,
          FX_DISABLE_KEYCHAIN: "1",
          FX_E2E_DISABLE_DOTENV: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "full-access",
          FX_GATEWAY_BASE_URL: host.baseUrl,
          FX_GATEWAY_CHAT_URL: host.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_NO_OPEN_BROWSER: "1",
          ...options.env,
        },
      });
      if (restores) await launched.waitForPane((pane) => pane.split("\n").some(isComposerLine), TIMEOUT);
      else await launched.waitForComposer(TIMEOUT);
      return launched;
    };
    const current = { session: await launch(`--model ${shellQuote(ALPHA)}`) };

    const cleanup = async () => {
      await current.session.kill();
      host.stop();
      issuer.stop();
      rmSync(dir, { recursive: true, force: true });
    };

    /** Ends fx: a crash kills it, so no exit write runs; a close ends its
     * terminal, as closing the window does. */
    const end = async (how: "crash" | "close") => {
      if (how === "crash") {
        process.kill(current.session.processPid(), "SIGKILL");
        await current.session.waitForPane(() => current.session.paneStatus().dead, TIMEOUT);
      }
      await current.session.kill();
    };

    /** Opens the session `id` again in the same profile and workspace. */
    const reopen = async (id: string) => {
      current.session = await launch(`--resume ${shellQuote(id)}`, true);
    };

    return {
      get tmuxSession() {
        return current.session;
      },
      host,
      sent,
      home,
      issuer,
      workspace,
      catalogResponsesWithoutAlpha: () => catalogResponsesWithoutAlpha,
      stderrPath,
      cleanup,
      end,
      reopen,
    };
  }

  test.skipIf(!tmuxAvailable())(
    "typed /model during definitive 404 model_not_found (alpha absent from catalog) resumes failed call once, handles second 404 without looping, and never sends on same or invalid model",
    async () => {
      let denyAlpha = false;
      let denyBeta = false;
      const run = await launchModelRecoveryTui("design-b-typed", {
        denyAlpha: () => denyAlpha,
        catalogHasAlpha: () => false,
        onRequest: ({ model }) => {
          if (denyBeta && model === BETA) return modelNotFound(BETA);
          return undefined;
        },
      });
      try {
        // Control: initial turn on team A with alpha succeeds.
        await run.tmuxSession.sendText("MREC_B_INIT");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${ALPHA}`, TIMEOUT);

        // Definitive 404 model_not_found on alpha (also absent from returned catalog).
        denyAlpha = true;
        const prompt1 = "MREC_B_TYPED_PROMPT";
        await run.tmuxSession.sendText(prompt1);
        await run.tmuxSession.waitForAllText(
          [`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"],
          TIMEOUT,
        );
        expect(run.sent).toHaveLength(2);

        // Opening and cancelling /model picker proves catalog without ALPHA was fetched and sends nothing.
        await run.tmuxSession.sendText("/model");
        const pickerPane = await run.tmuxSession.waitForAllText(["esc close", BETA, GAMMA], TIMEOUT);
        expect(run.catalogResponsesWithoutAlpha()).toBeGreaterThanOrEqual(1);
        const pickerSection = pickerPane.slice(pickerPane.lastIndexOf("Models"));
        expect(pickerSection).toContain(BETA);
        expect(pickerSection).toContain(GAMMA);
        expect(pickerSection).not.toContain(ALPHA);
        await run.tmuxSession.sendKeys("Escape");
        await run.tmuxSession.waitForPane((pane) => !pane.includes("esc close") && hasEmptyComposer(pane), TIMEOUT);
        expect(run.sent).toHaveLength(2);

        // Choosing the SAME rejected model or an UNLISTED/INVALID typed model sends NOTHING.
        await run.tmuxSession.sendText(`/model ${ALPHA}`);
        await run.tmuxSession.waitForText(`Next turn will use ${ALPHA} (`, TIMEOUT);
        await run.tmuxSession.sendText("/model invalid-provider/not-in-catalog");
        await run.tmuxSession.waitForText("Next turn will use invalid-provider/not-in-catalog (", TIMEOUT);
        expect(run.sent).toHaveLength(2);

        // Deliberate valid DIFFERENT model (beta) resumes the failed call ONCE on the same turn — no Esc, no second Enter!
        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        const resumedPane = await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_3_${BETA}`, TIMEOUT);
        expect(resumedPane).toContain(`Continuing with ${BETA} (`);
        expect(resumedPane).not.toContain(`Next turn will use ${BETA} (`);
        expect(resumedPane).not.toContain("Waiting request still targets");
        expect(resumedPane).not.toContain("Model unavailable · Enter retries");

        expect(run.sent.map((c) => `${c.login}/${c.team}/${c.model}/${c.status}`)).toEqual([
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${ALPHA}/200`,
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${ALPHA}/404`,
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${BETA}/200`,
        ]);
        expect(run.sent[2]!.body).toContain(prompt1);

        // Second model rejection: beta ALSO fails with 404 -> waits again (no loop!) -> deliberate pick of gamma succeeds once.
        denyBeta = true;
        const prompt2 = "MREC_B_SECOND_404";
        await run.tmuxSession.sendText(prompt2);
        await run.tmuxSession.waitForAllText(
          [`Model '${BETA}' not found`, "The provider rejected this request · press esc"],
          TIMEOUT,
        );
        expect(run.sent).toHaveLength(4);
        // Picking gamma resumes step 0 once on gamma.
        await run.tmuxSession.sendText(`/model ${GAMMA} low normal`);
        const gammaPane = await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_5_${GAMMA}`, TIMEOUT);
        expect(gammaPane).toContain(`Continuing with ${GAMMA} (`);
        expect(gammaPane).not.toContain(`Next turn will use ${GAMMA} (`);
        expect(run.sent.map((c) => `${c.login}/${c.team}/${c.model}/${c.status}`)).toEqual([
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${ALPHA}/200`,
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${ALPHA}/404`,
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${BETA}/200`,
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${BETA}/404`,
          `${SYNTH_LOGIN_LABEL}/${FX_LOGIN_TEAM_ID}/${GAMMA}/200`,
        ]);
        expect(run.sent[4]!.body).toContain(prompt2);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  // An older fx shares the same login and rewrites it while the turn waits
  // for a model pick: fx checks the account before the turn goes on
  // (`LoginPerTeam.tla` NoSilentAccountSwitch, NoSilentMove).
  const accountOf = (token: string): string | null =>
    token.startsWith("tok-a1-") || token.startsWith("tok-c1-") ? "user_x" : token.startsWith("tok-b1-") ? "user_y" : null;

  function olderFxRewritesLogin(home: string, accessToken: string, teamId: string, issuerUrl: string): void {
    const path = join(home, ".fx", "auth.json");
    writeFileSync(`${path}.older`, JSON.stringify({
      version: 1,
      issuer: issuerUrl,
      client_id: "test-client",
      access_token: accessToken,
      refresh_token: `${accessToken}-refresh`,
      expires_at_ms: Date.now() + 60 * 60 * 1000,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: teamId,
    }) + "\n", { mode: 0o600 });
    renameSync(`${path}.older`, path);
  }

  test.skipIf(!tmuxAvailable())(
    "a model pick after a 404 goes on with the chat's own team when an older fx renewed the same account's login and picked another team",
    async () => {
      let denyAlpha = false;
      let refuseRenewedToken = false;
      const run = await launchModelRecoveryTui("older-fx-same-account", {
        denyAlpha: () => denyAlpha,
        catalogHasAlpha: () => false,
        expiredLogin: true,
        issuer: { refresh: (count) => `tok-a1-${count + 1}`, userinfo: accountOf },
        onRequest: ({ headers }) => (refuseRenewedToken && bearer(headers) === "tok-a1-2" ? unauthorized() : undefined),
      });
      try {
        // The first prompt renews the old login, which learns its account.
        await run.tmuxSession.sendText("MREC_OLDER_INIT");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${ALPHA}`, TIMEOUT);
        expect(JSON.parse(readFileSync(join(run.home, ".fx", "auth.json"), "utf8")).fx_account).toBe("user_x");

        denyAlpha = true;
        const prompt = "MREC_OLDER_SAME_ACCOUNT";
        await run.tmuxSession.sendText(prompt);
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"], TIMEOUT);

        // While the turn waits, the older fx renews the login and picks
        // another team; the gateway no longer takes this chat's token.
        olderFxRewritesLogin(run.home, "tok-a1-9", "team_other", run.issuer.issuerUrl);
        refuseRenewedToken = true;
        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        const pane = await run.tmuxSession.waitForReplyAndTurnEnd(`_${BETA}`, TIMEOUT);
        expect(pane).toContain(`Continuing with ${BETA} (`);
        expect(pane).not.toContain("An older fx changed the login");

        const last = run.sent.at(-1)!;
        expect(`${last.login}/${last.team}/${last.model}/${last.status}`).toBe(`a1/${FX_LOGIN_TEAM_ID}/${BETA}/200`);
        expect(bearer(run.host.requests.at(-1)!.headers)).toBe("tok-a1-9");
        expect(last.body).toContain(prompt);
        expect(run.sent.some((call) => call.team === "team_other")).toBe(false);
        // The older fx keeps its login and team; fx only noted the account.
        const record = JSON.parse(readFileSync(join(run.home, ".fx", "auth.json"), "utf8"));
        expect(record.access_token).toBe("tok-a1-9");
        expect(record.team_id).toBe("team_other");
        expect(record.fx_account).toBe("user_x");
        expect(run.issuer.refreshes).toHaveLength(1);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "a model pick after a post-tool 404 pauses when an older fx signed in as another account, and after the sign-in the turn goes on with the picked model and runs its tool once",
    async () => {
      let denyAlpha = false;
      let refuseRenewedToken = false;
      let phase: "idle" | "emit_write" | "after_tool" = "idle";
      let writeToolCalls = 0;
      const run = await launchModelRecoveryTui("older-fx-other-account", {
        denyAlpha: () => denyAlpha,
        catalogHasAlpha: () => false,
        expiredLogin: true,
        issuer: { refresh: (count) => `tok-a1-${count + 1}`, userinfo: accountOf, deviceSignIn: { accessToken: "tok-c1-1" } },
        onRequest: ({ body, headers, model }) => {
          if (refuseRenewedToken && bearer(headers) === "tok-a1-2") return unauthorized();
          if (phase === "emit_write" && body.includes("MREC_OLDER_TOOL_PROMPT")) {
            phase = "after_tool";
            writeToolCalls += 1;
            return fakeGatewayToolCall("call_write_older", "write_file", { path: "older.txt", content: "OLDER_V1\n" });
          }
          if (phase === "after_tool" && model === ALPHA) return modelNotFound(ALPHA);
          return undefined;
        },
      });
      try {
        await run.tmuxSession.sendText("MREC_OLDER_INIT");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${ALPHA}`, TIMEOUT);

        // The tool runs once, then the next request on alpha gets a 404.
        phase = "emit_write";
        await run.tmuxSession.sendText("MREC_OLDER_TOOL_PROMPT");
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"], TIMEOUT);
        const writtenPath = join(run.workspace, "older.txt");
        expect(readFileSync(writtenPath, "utf8")).toBe("OLDER_V1\n");
        writeFileSync(writtenPath, "OLDER_V1\nSENTINEL_AFTER_404\n");

        // While the turn waits, an older fx signs in as another account.
        olderFxRewritesLogin(run.home, "tok-b1-1", "team_other", run.issuer.issuerUrl);
        refuseRenewedToken = true;
        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        await run.tmuxSession.waitForText("An older fx changed the login. Confirm your account to continue.", TIMEOUT);
        expect(run.host.requests.some((request) => bearer(request.headers).startsWith("tok-b1-"))).toBe(false);

        // fx opens the sign-in itself; confirming the account continues the
        // same turn on the picked model, with the tool's result.
        const resumed = await run.tmuxSession.waitForPane(
          (pane) => pane.includes("Example Team") || pane.includes("POST_OLDER_RESUMED") || /REPLY_\d+_beta/.test(pane),
          TIMEOUT,
        );
        if (resumed.includes("Example Team") && !/REPLY_\d+_/.test(resumed.slice(resumed.lastIndexOf("Example Team")))) {
          await run.tmuxSession.sendKeys("Enter");
        }
        const done = await run.tmuxSession.waitForReplyAndTurnEnd(`_${BETA}`, TIMEOUT);
        expect(done).toContain("REPLY_");
        const last = run.sent.at(-1)!;
        expect(`${last.login}/${last.team}/${last.model}/${last.status}`).toBe(`c1/${FX_LOGIN_TEAM_ID}/${BETA}/200`);
        expect(last.body).toContain("call_write_older");
        expect(writeToolCalls).toBe(1);
        expect(readFileSync(writtenPath, "utf8")).toBe("OLDER_V1\nSENTINEL_AFTER_404\n");
        expect(run.host.requests.some((request) => bearer(request.headers).startsWith("tok-b1-"))).toBe(false);
        // The older fx keeps its login.
        expect(JSON.parse(readFileSync(join(run.home, ".fx", "auth.json"), "utf8")).access_token).toBe("tok-b1-1");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  // A chat that never renewed the old login never learned its account. A
  // model pick after an older fx renewed it learns the account of the turn's
  // own token, then checks the new token against it, instead of stopping.
  for (const olderFx of [
    { account: "the same account", token: "tok-a1-9", sends: "tok-a1-9" },
    { account: "another account", token: "tok-b1-1", sends: SYNTH_TOKEN },
  ] as const) {
    test.skipIf(!tmuxAvailable())(
      `a model pick after a 404 goes on without a stop when an older fx renewed an unlearned login as ${olderFx.account}`,
      async () => {
        let denyAlpha = false;
        const userinfoTokens: string[] = [];
        const run = await launchModelRecoveryTui(`older-fx-unlearned-${olderFx.token}`, {
          denyAlpha: () => denyAlpha,
          catalogHasAlpha: () => false,
          issuer: {
            userinfo: (token) => {
              userinfoTokens.push(token);
              return accountOf(token);
            },
          },
        });
        try {
          await run.tmuxSession.sendText("MREC_UNLEARNED_INIT");
          await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${ALPHA}`, TIMEOUT);
          expect(userinfoTokens).toEqual([]);

          denyAlpha = true;
          const prompt = "MREC_UNLEARNED_PICK";
          await run.tmuxSession.sendText(prompt);
          await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"], TIMEOUT);

          // While the turn waits, the older fx renews the login on the same team.
          olderFxRewritesLogin(run.home, olderFx.token, FX_LOGIN_TEAM_ID, run.issuer.issuerUrl);
          await run.tmuxSession.sendText(`/model ${BETA} low normal`);
          const pane = await run.tmuxSession.waitForReplyAndTurnEnd(`_${BETA}`, TIMEOUT);
          expect(pane).toContain(`Continuing with ${BETA} (`);
          expect(pane).not.toContain("model error");
          expect(pane).not.toContain("An older fx changed the login");

          const last = run.sent.at(-1)!;
          expect(`${last.team}/${last.model}/${last.status}`).toBe(`${FX_LOGIN_TEAM_ID}/${BETA}/200`);
          expect(last.body).toContain(prompt);
          expect(bearer(run.host.requests.at(-1)!.headers)).toBe(olderFx.sends);
          expect(run.host.requests.some((request) => bearer(request.headers).startsWith("tok-b1-"))).toBe(false);
          // fx asked who the turn's token belongs to, then who the new one does.
          expect(userinfoTokens).toEqual([SYNTH_TOKEN, olderFx.token]);
          expect(run.issuer.refreshes).toHaveLength(0);
          // The older fx keeps its login.
          expect(JSON.parse(readFileSync(join(run.home, ".fx", "auth.json"), "utf8")).access_token).toBe(olderFx.token);
          expect(readFileSync(run.stderrPath, "utf8")).toBe("");
        } finally {
          await run.cleanup();
        }
      },
      TIMEOUT * 3,
    );
  }

  // The finding behind the rule: the turn's own token expired during the
  // wait, so the issuer will not name its account, and another account's
  // login is saved on the same team. fx must neither send that login nor
  // keep a token whose 401 would renew to it.
  test.skipIf(!tmuxAvailable())(
    "a model pick after a 404 stops and says why when the turn's own token can no longer be named and another account's login is saved",
    async () => {
      let denyAlpha = false;
      let turnTokenExpired = false;
      const userinfoTokens: string[] = [];
      const run = await launchModelRecoveryTui("older-fx-unnamed-turn", {
        denyAlpha: () => denyAlpha,
        catalogHasAlpha: () => false,
        issuer: {
          userinfo: (token) => {
            userinfoTokens.push(token);
            return turnTokenExpired && token === SYNTH_TOKEN ? null : accountOf(token);
          },
        },
        onRequest: ({ headers }) => (turnTokenExpired && bearer(headers) === SYNTH_TOKEN ? unauthorized() : undefined),
      });
      try {
        await run.tmuxSession.sendText("MREC_UNNAMED_INIT");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${ALPHA}`, TIMEOUT);

        denyAlpha = true;
        const prompt = "MREC_UNNAMED_PICK";
        await run.tmuxSession.sendText(prompt);
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"], TIMEOUT);

        // While the turn waits, its token expires and an older fx signs in
        // as another account on the same team.
        turnTokenExpired = true;
        olderFxRewritesLogin(run.home, "tok-b1-1", FX_LOGIN_TEAM_ID, run.issuer.issuerUrl);
        const sentBefore = run.host.requests.length;
        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        const stopped = await run.tmuxSession.waitForPane(
          (pane) =>
            pane.includes("fx could not confirm the login's account, so this turn stopped.") &&
            (lastComposerLine(pane)?.includes(prompt) ?? false),
          TIMEOUT,
        );
        expect(stopped).toContain("Your prompt is back in the composer. Send it again to continue.");
        expect(run.host.requests).toHaveLength(sentBefore);
        expect(run.host.requests.some((request) => bearer(request.headers).startsWith("tok-b1-"))).toBe(false);
        expect(userinfoTokens).toEqual([SYNTH_TOKEN]);
        expect(run.issuer.refreshes).toHaveLength(0);
        // The older fx keeps its login.
        expect(JSON.parse(readFileSync(join(run.home, ".fx", "auth.json"), "utf8")).access_token).toBe("tok-b1-1");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  type RecoveryRun = Awaited<ReturnType<typeof launchModelRecoveryTui>>;
  const WAITING_STATUS = "The provider rejected this request · press esc";

  async function waitForModelRejection(run: RecoveryRun, model: string): Promise<string> {
    return run.tmuxSession.waitForAllText([`Model '${model}' not found`, WAITING_STATUS], TIMEOUT);
  }

  /** Picks `model` in the interactive picker, filtering by `filter`, and
   * accepts the effort and speed rows the picker offers. */
  async function pickInPicker(run: RecoveryRun, model: string, filter: string): Promise<void> {
    await run.tmuxSession.sendText("/model");
    await run.tmuxSession.waitForAllText(["esc close", model], TIMEOUT);
    await run.tmuxSession.sendLiteral(filter);
    await run.tmuxSession.waitForAllText(["esc close", model], TIMEOUT);
    await run.tmuxSession.sendKeys("Enter");
    await run.tmuxSession.waitForPane(
      (pane) => (lastComposerLine(pane)?.includes(`/model ${model}`) ?? false) && pane.includes("high"),
      TIMEOUT,
    );
    const effortLine = lastComposerLine(await run.tmuxSession.capturePane()) ?? "";
    await run.tmuxSession.sendKeys("Enter");
    await run.tmuxSession.waitForPane(
      (pane) => (lastComposerLine(pane) ?? "") !== effortLine && pane.includes("fast"),
      TIMEOUT,
    );
    await run.tmuxSession.sendKeys("Enter");
  }

  /** Esc ends the wait; the prompt must come back to the composer, and
   * nothing is sent again. */
  async function cancelAndExpectPrompt(run: RecoveryRun, prompt: string): Promise<void> {
    const callsBeforeEsc = run.sent.length;
    await run.tmuxSession.sendKeys("Escape");
    const pane = await run.tmuxSession.waitForPane((p) => !p.includes(WAITING_STATUS) && p.includes("Cancelled"), TIMEOUT);
    // The prompt comes back in the same drain as the cancel notice.
    const restored = await run.tmuxSession
      .waitForPane((p) => lastComposerLine(p)?.includes(prompt) ?? false, 10_000)
      .catch(() => pane);
    expect(lastComposerLine(restored) ?? "").toContain(prompt);
    expect(run.sent).toHaveLength(callsBeforeEsc);
  }

  /** Ctrl-C empties a composer that holds a draft, all of its lines. */
  async function clearComposer(run: RecoveryRun): Promise<void> {
    await run.tmuxSession.sendKeys("C-c");
    await run.tmuxSession.waitForPane((pane) => lastComposerLine(pane)?.trim() === "┃", TIMEOUT);
  }

  /** How many user messages of the model request `body` hold `marker`. */
  function userCopies(body: string, marker: string): number {
    return parseGatewayRequest(body).prompt.filter((m) => m.role === "user" && contentText(m.content).includes(marker)).length;
  }

  /** How many interruption notes the model request `body` carries. */
  function interruptionNotes(body: string): number {
    return userCopies(body, "<turn_aborted>");
  }

  for (const how of ["typed", "picker"] as const) {
    test.skipIf(!tmuxAvailable())(
      `Esc on a later 404 after a ${how} model-pick recovery gives the prompt back`,
      async () => {
        let denyAlpha = false;
        let denyBeta = false;
        const run = await launchModelRecoveryTui(`esc-after-${how}-recovery`, {
          denyAlpha: () => denyAlpha,
          catalogHasAlpha: () => true,
          onRequest: ({ model }) => (denyBeta && model === BETA ? modelNotFound(BETA) : undefined),
        });
        try {
          await run.tmuxSession.sendText("MREC_LATER_INIT");
          await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${ALPHA}`, TIMEOUT);

          denyAlpha = true;
          await run.tmuxSession.sendText("MREC_LATER_FIRST");
          await waitForModelRejection(run, ALPHA);
          if (how === "typed") await run.tmuxSession.sendText(`/model ${BETA} low normal`);
          else await pickInPicker(run, BETA, "model-beta");
          await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_3_${BETA}`, TIMEOUT);

          denyBeta = true;
          const prompt = `MREC_LATER_SECOND_${how.toUpperCase()}`;
          await run.tmuxSession.sendText(prompt);
          await waitForModelRejection(run, BETA);
          expect(run.sent.map((c) => `${c.model}/${c.status}`)).toEqual([
            `${ALPHA}/200`,
            `${ALPHA}/404`,
            `${BETA}/200`,
            `${BETA}/404`,
          ]);
          await cancelAndExpectPrompt(run, prompt);
        } finally {
          await run.cleanup();
        }
      },
      TIMEOUT * 4,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "Esc on a 404 gives the prompt back after effort and speed changes, made idle or while an earlier request waited",
    async () => {
      const run = await launchModelRecoveryTui("esc-after-settings", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
      });
      try {
        // An effort change before the first prompt.
        await run.tmuxSession.sendText("/effort high");
        await run.tmuxSession.waitForText(`Reasoning effort set to high for ${ALPHA}`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_SETTINGS_FIRST");
        await waitForModelRejection(run, ALPHA);
        // An effort change while that request waits applies to the next turn.
        await run.tmuxSession.sendText("/effort low");
        await run.tmuxSession.waitForText(`Next turn will use reasoning effort low for ${ALPHA}`, TIMEOUT);
        await cancelAndExpectPrompt(run, "MREC_SETTINGS_FIRST");
        await clearComposer(run);

        // This turn starts with fx's note of the effort change.
        await run.tmuxSession.sendText("MREC_SETTINGS_AFTER_EFFORT");
        await waitForModelRejection(run, ALPHA);
        await run.tmuxSession.sendText("/fast");
        await run.tmuxSession.waitForText("fast: on", TIMEOUT);
        await cancelAndExpectPrompt(run, "MREC_SETTINGS_AFTER_EFFORT");
        await clearComposer(run);

        // And this one after the speed change.
        await run.tmuxSession.sendText("MREC_SETTINGS_AFTER_FAST");
        await waitForModelRejection(run, ALPHA);
        await cancelAndExpectPrompt(run, "MREC_SETTINGS_AFTER_FAST");
        expect(run.sent.every((call) => call.model === ALPHA && call.status === 404)).toBe(true);
        expect(run.sent).toHaveLength(3);
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  test.skipIf(!tmuxAvailable())(
    "Esc on a 404 gives back a multiline prompt with its lines and a large pasted prompt whole",
    async () => {
      const run = await launchModelRecoveryTui("esc-multiline", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
      });
      try {
        // Sending the restored text again proves it came back unchanged: the
        // second request carries exactly the bytes of the first.
        const multiline = "MREC_ML_FIRST\n  MREC_ML_INDENTED\n\nMREC_ML_LAST";
        await run.tmuxSession.pasteText(multiline);
        await run.tmuxSession.sendKeys("Enter");
        await waitForModelRejection(run, ALPHA);
        expect(run.sent.at(-1)!.body).toContain(JSON.stringify(multiline).slice(1, -1));
        await cancelAndExpectPrompt(run, "MREC_ML_LAST");
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(() => run.sent.length === 2, TIMEOUT);
        await waitForModelRejection(run, ALPHA);
        expect(run.sent[1]!.body).toContain(JSON.stringify(multiline).slice(1, -1));
        // The given-back prompt left the conversation: the resend carries it once.
        expect(userCopies(run.sent[1]!.body, "MREC_ML_LAST")).toBe(1);
        expect(interruptionNotes(run.sent[1]!.body)).toBe(0);
        await cancelAndExpectPrompt(run, "MREC_ML_LAST");
        await clearComposer(run);

        const large = Array.from({ length: 400 }, (_, i) => `MREC_PASTE_LINE_${String(i).padStart(4, "0")} ${"x".repeat(60)}`).join("\n");
        await run.tmuxSession.pasteText(large);
        await run.tmuxSession.sendKeys("Enter");
        await waitForModelRejection(run, ALPHA);
        expect(run.sent.at(-1)!.body).toContain(JSON.stringify(large).slice(1, -1));
        await cancelAndExpectPrompt(run, "MREC_PASTE_LINE_0399");
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(() => run.sent.length === 4, TIMEOUT);
        expect(run.sent[3]!.body).toContain(JSON.stringify(large).slice(1, -1));
        expect(userCopies(run.sent[3]!.body, "MREC_PASTE_LINE_0399")).toBe(1);
        expect(userCopies(run.sent[3]!.body, "MREC_ML_LAST")).toBe(0);
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  function countCancelledLines(text: string): number {
    return text.split("\n").filter((line) => line.trim().startsWith("▪ Cancelled")).length;
  }

  async function waitForCancelledScrollback(run: RecoveryRun, expectedCancels: number, timeoutMs: number): Promise<string> {
    const pattern = new RegExp(Array.from({ length: expectedCancels }, () => "^\\s*▪ Cancelled").join("[\\s\\S]*?"), "m");
    return run.tmuxSession.waitForScrollbackText(pattern, timeoutMs).catch(() => run.tmuxSession.captureFullScrollback());
  }

  test.skipIf(!tmuxAvailable())(
    "Esc on a 404 settles Cancelling to Cancelled when the cancel marker runs after give-back",
    async () => {
      const cancelTimeoutMs = 15_000;
      const run = await launchModelRecoveryTui("esc-deferred-give-back", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        env: { FX_TEST_CANCEL_MARK_DEFERRED: "1" },
      });
      const expectSettled = async (tail: string, expectedCancels: number) => {
        const callsBeforeEsc = run.sent.length;
        await run.tmuxSession.sendKeys("Escape");
        const pane = await run.tmuxSession.waitForPane(
          (p) => !p.includes(WAITING_STATUS) && !p.includes("Cancelling") && p.includes("Cancelled"),
          cancelTimeoutMs,
        );
        expect(pane).not.toContain("Cancelling");
        expect(pane).toContain("Cancelled");
        const restored = await run.tmuxSession
          .waitForPane((p) => !p.includes("Cancelling") && (lastComposerLine(p)?.includes(tail) ?? false), cancelTimeoutMs)
          .catch(() => pane);
        expect(lastComposerLine(restored) ?? "").toContain(tail);
        expect(restored).not.toContain("Cancelling");
        const scrollback = await waitForCancelledScrollback(run, expectedCancels, cancelTimeoutMs);
        expect(scrollback).not.toContain("Cancelling");
        expect(countCancelledLines(scrollback)).toBe(expectedCancels);
        expect(run.sent).toHaveLength(callsBeforeEsc);
      };
      try {
        const multiline = "MREC_DEF_ML_FIRST\n  MREC_DEF_ML_INDENTED\n\nMREC_DEF_ML_LAST";
        await run.tmuxSession.pasteText(multiline);
        await run.tmuxSession.sendKeys("Enter");
        await waitForModelRejection(run, ALPHA);
        await expectSettled("MREC_DEF_ML_LAST", 1);

        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(() => run.sent.length === 2, TIMEOUT);
        await waitForModelRejection(run, ALPHA);
        expect(run.sent[1]!.body).toContain(JSON.stringify(multiline).slice(1, -1));
        expect(userCopies(run.sent[1]!.body, "MREC_DEF_ML_LAST")).toBe(1);
        expect(interruptionNotes(run.sent[1]!.body)).toBe(0);
        await expectSettled("MREC_DEF_ML_LAST", 2);
        await clearComposer(run);

        const large = Array.from({ length: 400 }, (_, i) => `MREC_DEF_PASTE_${String(i).padStart(4, "0")} ${"x".repeat(60)}`).join("\n");
        await run.tmuxSession.pasteText(large);
        await run.tmuxSession.sendKeys("Enter");
        await waitForModelRejection(run, ALPHA);
        await expectSettled("MREC_DEF_PASTE_0399", 3);

        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(() => run.sent.length === 4, TIMEOUT);
        expect(run.sent[3]!.body).toContain(JSON.stringify(large).slice(1, -1));
        expect(userCopies(run.sent[3]!.body, "MREC_DEF_PASTE_0399")).toBe(1);
        expect(userCopies(run.sent[3]!.body, "MREC_DEF_ML_LAST")).toBe(0);
        expect(interruptionNotes(run.sent[3]!.body)).toBe(0);
        expect(readFileSync(run.stderrPath, "utf8")).not.toContain("panic");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  test.skipIf(!tmuxAvailable())(
    "20 fixed seeds settle Cancelling after Esc on a 404 across prompt shapes and marker timing",
    async () => {
      const cancelTimeoutMs = 15_000;
      const shapes = ["single", "multiline", "paste400"] as const;
      const cases = Array.from({ length: 20 }, (_, i) => {
        const seed = (0x5a17_d101 + i * 97) >>> 0;
        let state = seed;
        const nextRand = () => {
          state = (state + 0x6d2b_79f5) >>> 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
        };
        const deferred = i === 0 ? true : i === 1 ? false : nextRand() < 0.6;
        const count = 1 + Math.floor(nextRand() * 3);
        const steps = Array.from({ length: count }, () => ({
          shape: shapes[Math.floor(nextRand() * shapes.length)]!,
          escDelayMs: Math.floor(nextRand() * 31),
        }));
        return { i, seed, deferred, steps };
      });
      expect(cases.some((c) => c.deferred)).toBe(true);
      expect(cases.some((c) => !c.deferred)).toBe(true);

      const runOne = async (c: (typeof cases)[number]) => {
        const run = await launchModelRecoveryTui(`esc-fuzz-${c.i}`, {
          denyAlpha: () => true,
          catalogHasAlpha: () => true,
          ...(c.deferred ? { env: { FX_TEST_CANCEL_MARK_DEFERRED: "1" } } : {}),
        });
        try {
          for (let stepIdx = 0; stepIdx < c.steps.length; stepIdx += 1) {
            const step = c.steps[stepIdx]!;
            const tag = `MREC_FUZZ_${c.i}_${stepIdx}`;
            const tail = `${tag}_TAIL`;
            if (step.shape === "single") {
              await run.tmuxSession.sendText(tail);
            } else if (step.shape === "multiline") {
              await run.tmuxSession.pasteText(`${tag}_HEAD\n  ${tag}_INDENT\n\n${tail}`);
              await run.tmuxSession.sendKeys("Enter");
            } else {
              const large = Array.from({ length: 400 }, (_, line) =>
                line === 399 ? tail : `${tag}_L${String(line).padStart(4, "0")} ${"x".repeat(60)}`,
              ).join("\n");
              await run.tmuxSession.pasteText(large);
              await run.tmuxSession.sendKeys("Enter");
            }
            await run.tmuxSession.waitForPane(() => run.sent.length === stepIdx + 1, TIMEOUT);
            await waitForModelRejection(run, ALPHA);
            if (step.escDelayMs > 0) await Bun.sleep(step.escDelayMs);
            await run.tmuxSession.sendKeys("Escape");
            const pane = await run.tmuxSession
              .waitForPane(
                (p) => !p.includes(WAITING_STATUS) && !p.includes("Cancelling") && p.includes("Cancelled"),
                cancelTimeoutMs,
              )
              .catch(async (err) => {
                const captured = await run.tmuxSession.capturePane();
                throw new Error(
                  `seed=0x${c.seed.toString(16)} deferred=${c.deferred} step=${stepIdx} shape=${step.shape} escDelayMs=${step.escDelayMs}: ${err}\n${captured}`,
                );
              });
            const restored = await run.tmuxSession
              .waitForPane((p) => !p.includes("Cancelling") && (lastComposerLine(p)?.includes(tail) ?? false), cancelTimeoutMs)
              .catch(() => pane);
            expect(lastComposerLine(restored) ?? "").toContain(tail);
            expect(restored).not.toContain("Cancelling");
            const expectedCancels = stepIdx + 1;
            const scrollback = await waitForCancelledScrollback(run, expectedCancels, cancelTimeoutMs);
            expect(scrollback).not.toContain("Cancelling");
            expect(countCancelledLines(scrollback)).toBe(expectedCancels);
            expect(run.sent).toHaveLength(expectedCancels);
            await clearComposer(run);
          }
          expect(readFileSync(run.stderrPath, "utf8")).not.toContain("panic");
        } finally {
          await run.cleanup();
        }
      };

      for (let i = 0; i < cases.length; i += 4) {
        await Promise.all(cases.slice(i, i + 4).map(runOne));
      }
    },
    TIMEOUT * 6,
  );

  /** The effort and speed one outgoing request asked for. */
  function requestSettings(body: string): { reasoning?: string; speed?: string } {
    const request = JSON.parse(body) as { reasoning?: string; providerOptions?: { gateway?: { speed?: string } } };
    return { reasoning: request.reasoning, speed: request.providerOptions?.gateway?.speed };
  }

  test.skipIf(!tmuxAvailable())(
    "the continued request carries the effort and speed picked with the replacement model, typed or in the picker",
    async () => {
      let denyBeta = false;
      const run = await launchModelRecoveryTui("continue-settings", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        onRequest: ({ model }) => (denyBeta && model === BETA ? modelNotFound(BETA) : undefined),
      });
      try {
        const rejection = ["The provider rejected this request · press esc"];
        // Low and fast on alpha; the typed pick asks for high and normal.
        await run.tmuxSession.sendText(`/model ${ALPHA} low fast`);
        await run.tmuxSession.waitForText(`Switched to ${ALPHA} (`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_SETTINGS_TYPED_DOWN");
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, ...rejection], TIMEOUT);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "low", speed: "fast" });
        await run.tmuxSession.sendText(`/model ${BETA} high normal`);
        const continued = await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_2_${BETA}`, TIMEOUT);
        expect(continued).toContain(`Continuing with ${BETA} (effort: high, speed: normal)`);
        expect(run.sent.at(-1)!.model).toBe(BETA);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "high", speed: undefined });

        // High and normal on beta; the typed pick asks for low and fast.
        denyBeta = true;
        await run.tmuxSession.sendText("MREC_SETTINGS_TYPED_UP");
        await run.tmuxSession.waitForAllText([`Model '${BETA}' not found`, ...rejection], TIMEOUT);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "high", speed: undefined });
        await run.tmuxSession.sendText(`/model ${GAMMA} low fast`);
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_4_${GAMMA}`, TIMEOUT);
        expect(run.sent.at(-1)!.model).toBe(GAMMA);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "low", speed: "fast" });

        // The picker: the request asks for the effort and speed it announces,
        // not the ones the rejected request had.
        await run.tmuxSession.sendText(`/model ${BETA} low fast`);
        await run.tmuxSession.waitForText(`Switched to ${BETA} (`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_SETTINGS_PICKER");
        await run.tmuxSession.waitForAllText([`Model '${BETA}' not found`, ...rejection], TIMEOUT);
        const rejectedSettings = requestSettings(run.sent.at(-1)!.body);
        expect(rejectedSettings).toEqual({ reasoning: "low", speed: "fast" });
        await run.tmuxSession.sendText("/model");
        await run.tmuxSession.waitForAllText(["esc close", GAMMA], TIMEOUT);
        await run.tmuxSession.sendLiteral("model-gamma");
        await run.tmuxSession.waitForPane((pane) => {
          const menuAt = pane.lastIndexOf("Models");
          if (menuAt === -1) return false;
          const menu = pane.slice(menuAt);
          return (lastComposerLine(pane)?.includes("model-gamma") ?? false) && menu.includes(GAMMA) && !menu.includes(BETA);
        }, TIMEOUT);
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(
          (pane) => (lastComposerLine(pane)?.includes(`/model ${GAMMA}`) ?? false) && pane.includes("model-gamma · low · ⚡︎"),
          TIMEOUT,
        );
        // Move off the current effort and speed in both rows, waiting on the footer preview transition.
        await run.tmuxSession.sendKeys("Down");
        await run.tmuxSession.waitForPane((pane) => pane.includes("model-gamma · medium · ⚡︎"), TIMEOUT);
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane((pane) => {
          const stageMarker = `/model ${GAMMA} medium`;
          const stageAt = pane.lastIndexOf(stageMarker);
          if (stageAt === -1) return false;
          const below = pane.slice(stageAt);
          return (lastComposerLine(pane)?.includes(stageMarker) ?? false) && below.includes("normal") && below.includes("fast");
        }, TIMEOUT);
        await run.tmuxSession.sendKeys("Down");
        await run.tmuxSession.waitForPane(
          (pane) => pane.includes("model-gamma · medium") && !pane.includes("model-gamma · medium · ⚡︎"),
          TIMEOUT,
        );
        await run.tmuxSession.sendKeys("Enter");
        const picked = await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_6_${GAMMA}`, TIMEOUT);
        const announced = [...picked.matchAll(new RegExp(`Continuing with ${GAMMA} \\(effort: (\\w+), speed: (\\w+)\\)`, "g"))].at(-1);
        expect(announced).toBeDefined();
        const [, effort, speed] = announced!;
        const pickedSettings = { reasoning: effort, speed: speed === "fast" ? "fast" : undefined };
        expect(pickedSettings).toEqual({ reasoning: "medium", speed: undefined });
        expect(pickedSettings).not.toEqual(rejectedSettings);
        expect(run.sent).toHaveLength(6);
        expect(run.sent.at(-1)!.model).toBe(GAMMA);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual(pickedSettings);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  const GPT6 = "openai/gpt-6.2";
  const REJECTED = "The provider rejected this request · press esc";

  /** The effort updates one outgoing request carries, in order (D106). */
  function effortUpdates(body: string): string[] {
    return [...body.matchAll(/"reasoningEffortUpdate":"(\w+)"/g)].map((match) => match[1]!);
  }

  /** The model, effort, and speed the last turn context in one outgoing request names. */
  function lastTurnContext(body: string): { model?: string; effort?: string; fast?: string } {
    const texts: string[] = [];
    const collect = (value: unknown) => {
      if (typeof value === "string") texts.push(value);
      else if (Array.isArray(value)) value.forEach(collect);
      else if (value && typeof value === "object") Object.values(value).forEach(collect);
    };
    collect(JSON.parse(body).prompt);
    const text = texts.join("\n");
    const last = (pattern: RegExp) => [...text.matchAll(pattern)].at(-1)?.[1];
    return { model: last(/^model: (\S+)$/gm), effort: last(/^effort: (\S+)$/gm), fast: last(/^fast_mode: (\S+)$/gm) };
  }

  /** Types `/model` with `settings` and waits for fx to say it switched, which it may have said for the model before. */
  async function switchModel(session: TmuxSession, model: string, settings: string): Promise<void> {
    const line = `Switched to ${model} (`;
    const count = async () => (await session.captureFullScrollback()).split(line).length;
    const before = await count();
    await session.sendText(`/model ${model} ${settings}`);
    const started = Date.now();
    while ((await count()) <= before) {
      if (Date.now() - started > TIMEOUT) throw new Error(`timed out waiting for "${line}"`);
      await Bun.sleep(50);
    }
  }

  /** Types `text` and waits for the turn to end on `model`'s reply; returns the request that got it. */
  async function typeAndWaitForReply(
    run: { tmuxSession: TmuxSession; sent: Array<{ model: string; status: number; body: string }> },
    text: string,
    model: string,
  ) {
    const before = run.sent.length;
    await run.tmuxSession.sendText(text);
    const answered = () => run.sent.findIndex((req, index) => index >= before && req.model === model && req.status === 200);
    await waitForCondition(() => answered() >= 0, `a reply from ${model}`);
    const index = answered();
    await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_${index + 1}_${model}`, TIMEOUT);
    return run.sent[index]!;
  }

  test.skipIf(!tmuxAvailable())(
    "a refused request that goes on on a GPT-6 model names the session's anchor and sends the picked effort as its update (D106)",
    async () => {
      const run = await launchModelRecoveryTui("continue-settings-to-gpt6", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        extraModels: [GPT6],
      });
      try {
        await switchModel(run.tmuxSession, GPT6, "high normal");
        const first = await typeAndWaitForReply(run, "MREC_TO_GPT6_ONE", GPT6);
        expect(requestSettings(first.body)).toEqual({ reasoning: "high", speed: undefined });
        expect(effortUpdates(first.body)).toEqual([]);

        await switchModel(run.tmuxSession, ALPHA, "low normal");
        await run.tmuxSession.sendText("MREC_TO_GPT6_TWO");
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, REJECTED], TIMEOUT);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "low", speed: undefined });
        const continued = await typeAndWaitForReply(run, `/model ${GPT6} medium normal`, GPT6);
        // The request keeps the session's first effort, so GPT-6 keeps its
        // prompt cache, and the pick rides as the turn's update.
        expect(requestSettings(continued.body)).toEqual({ reasoning: "high", speed: undefined });
        expect(effortUpdates(continued.body)).toEqual(["medium"]);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  test.skipIf(!tmuxAvailable())(
    "a refused GPT-6 request that goes on on another model saves no effort update for later GPT-6 turns to replay (D106)",
    async () => {
      let denyGpt6 = false;
      const run = await launchModelRecoveryTui("continue-settings-from-gpt6", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        extraModels: [GPT6],
        onRequest: ({ model }) => (denyGpt6 && model === GPT6 ? modelNotFound(GPT6) : undefined),
      });
      try {
        await switchModel(run.tmuxSession, GPT6, "high normal");
        await typeAndWaitForReply(run, "MREC_FROM_GPT6_ONE", GPT6);

        denyGpt6 = true;
        await run.tmuxSession.sendText("MREC_FROM_GPT6_TWO");
        await run.tmuxSession.waitForAllText([`Model '${GPT6}' not found`, REJECTED], TIMEOUT);
        const picked = await typeAndWaitForReply(run, `/model ${BETA} medium normal`, BETA);
        expect(requestSettings(picked.body)).toEqual({ reasoning: "medium", speed: undefined });
        expect(effortUpdates(picked.body)).toEqual([]);

        // Back on GPT-6 at the anchor's effort: the turn beta answered saved
        // no update, so the request replays none and needs none of its own.
        denyGpt6 = false;
        await switchModel(run.tmuxSession, GPT6, "high normal");
        const back = await typeAndWaitForReply(run, "MREC_FROM_GPT6_THREE", GPT6);
        expect(requestSettings(back.body)).toEqual({ reasoning: "high", speed: undefined });
        expect(effortUpdates(back.body)).toEqual([]);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  test.skipIf(!tmuxAvailable())(
    "every step after a replacement pick sends the picked effort and speed, and its turn context names them",
    async () => {
      let betaSteps = 0;
      const run = await launchModelRecoveryTui("continue-settings-steps", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        onRequest: ({ model, body }) => {
          if (model !== BETA || !body.includes("MREC_STEPS")) return undefined;
          betaSteps += 1;
          return betaSteps === 1 ? fakeGatewayToolCall("read_after_pick", "read_file", { path: "notes.txt" }) : undefined;
        },
      });
      try {
        writeFileSync(join(run.workspace, "notes.txt"), "NOTES_AFTER_PICK\n");
        await run.tmuxSession.sendText(`/model ${ALPHA} low fast`);
        await run.tmuxSession.waitForText(`Switched to ${ALPHA} (`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_STEPS");
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, REJECTED], TIMEOUT);
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "low", speed: "fast" });
        await run.tmuxSession.sendText(`/model ${BETA} high normal`);
        await waitForCondition(() => betaSteps === 2, "beta's step after the tool");
        const steps = run.sent.filter((req) => req.model === BETA && req.body.includes("MREC_STEPS"));
        expect(steps).toHaveLength(2);
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_${run.sent.indexOf(steps[1]!) + 1}_${BETA}`, TIMEOUT);
        for (const req of steps) expect(requestSettings(req.body)).toEqual({ reasoning: "high", speed: undefined });
        // The second step carries the tool's result, and its turn context
        // tells the model what it now runs with, not what alpha had.
        expect(steps[1]!.body).toContain("NOTES_AFTER_PICK");
        expect(lastTurnContext(steps[1]!.body)).toEqual({ model: BETA, effort: "high", fast: "false" });
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "a request killed after a pick of normal speed resumes on the picked model at normal speed",
    async () => {
      const held: HoldState = { started: false, cancelled: false };
      const run = await launchModelRecoveryTui("continue-settings-resume", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        relaunchable: true,
        onRequest: ({ model, body }) => {
          if (model !== BETA || !body.includes("MREC_RESUME") || held.started) return undefined;
          return heldGatewayResponse(held);
        },
      });
      try {
        await run.tmuxSession.sendText(`/model ${ALPHA} low fast`);
        await run.tmuxSession.waitForText(`Switched to ${ALPHA} (`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_RESUME");
        await run.tmuxSession.waitForAllText([`Model '${ALPHA}' not found`, REJECTED], TIMEOUT);
        await run.tmuxSession.sendText(`/model ${BETA} high normal`);
        await waitForCondition(() => held.started, "the continued request on beta");
        expect(requestSettings(run.sent.at(-1)!.body)).toEqual({ reasoning: "high", speed: undefined });

        const id = rootSessionIds(run.home)[0]!;
        await run.end("crash");
        const before = run.sent.length;
        await run.reopen(id);
        const resumedIndex = () => run.sent.findIndex((req, index) => index >= before && req.body.includes("MREC_RESUME"));
        await waitForCondition(() => resumedIndex() >= 0, "the resumed request");
        const index = resumedIndex();
        // The resumed request goes on with the pick, never alpha's speed.
        expect(run.sent[index]!.model).toBe(BETA);
        expect(requestSettings(run.sent[index]!.body)).toEqual({ reasoning: "high", speed: undefined });
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_${index + 1}_${BETA}`, TIMEOUT);
        expect(run.sent.slice(before).map((req) => req.model)).toEqual([BETA]);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  /** The PNG images one outgoing request carries. */
  function pngsIn(body: string): number {
    return (JSON.parse(body).prompt as Array<{ content?: unknown }>)
      .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
      .filter((part) => part.type === "file" && part.mediaType === "image/png").length;
  }

  test.skipIf(!tmuxAvailable())(
    "a 404 for a missing model on a prompt with an image waits for a model pick at once, and the picked model gets the image",
    async () => {
      const run = await launchModelRecoveryTui("missing-model-image", {
        denyAlpha: () => true,
        catalogHasAlpha: () => true,
        vision: true,
      });
      try {
        writeFileSync(join(run.workspace, "pixel.png"), solidPng(4, 4));
        await run.tmuxSession.sendText("MREC_IMAGE_PROMPT @pixel.png please");
        const waiting = await run.tmuxSession.waitForAllText(
          [`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"],
          TIMEOUT,
        );
        // The image was not the cause, so no request goes out without it.
        expect(waiting).not.toContain("so fx sent it again without the image");
        expect(run.sent.map((call) => `${call.model}/${call.status}/${pngsIn(call.body)}`)).toEqual([`${ALPHA}/404/1`]);

        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_2_${BETA}`, TIMEOUT);
        expect(run.sent.map((call) => `${call.model}/${call.status}/${pngsIn(call.body)}`)).toEqual([
          `${ALPHA}/404/1`,
          `${BETA}/200/1`,
        ]);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  for (const ending of ["Esc on a 404", "a provider refusal"] as const) {
    test.skipIf(!tmuxAvailable())(
      `${ending} gives a prompt with an image back to the composer as its text`,
      async () => {
        let refuse = ending === "a provider refusal";
        const run = await launchModelRecoveryTui(`image-copy-${refuse ? "refusal" : "esc"}`, {
          denyAlpha: () => ending === "Esc on a 404",
          catalogHasAlpha: () => true,
          vision: true,
          onRequest: () => {
            if (!refuse) return undefined;
            refuse = false;
            return fakeGatewaySse([
              { type: "error", error: { code: "cyber_policy", message: CYBER_POLICY_REFUSAL, statusCode: 400 } },
              { type: "finish", finishReason: { unified: "error" } },
            ]);
          },
        });
        try {
          writeFileSync(join(run.workspace, "pixel.png"), solidPng(4, 4));
          await run.tmuxSession.sendText("MREC_IMAGE_COPY @pixel.png please");
          const copy = "MREC_IMAGE_COPY [Image #1] please";
          if (ending === "Esc on a 404") {
            await waitForModelRejection(run, ALPHA);
            await cancelAndExpectPrompt(run, copy);
          } else {
            await run.tmuxSession.waitForPane(
              (pane) =>
                pane.replace(/\s+/g, " ").includes("The provider refused the request") &&
                (lastComposerLine(pane)?.includes(copy) ?? false),
              TIMEOUT,
            );
          }
          // The composer cannot hold the image, so the turn keeps the
          // prompt with it, and nothing went again on its own.
          expect(run.sent.map((call) => `${call.status}/${pngsIn(call.body)}`)).toEqual([ending === "Esc on a 404" ? "404/1" : "200/1"]);
        } finally {
          await run.cleanup();
        }
      },
      TIMEOUT * 3,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "a 404 that says the model refuses image input still goes again once without the image",
    async () => {
      const run = await launchModelRecoveryTui("image-input-refusal", {
        denyAlpha: () => false,
        catalogHasAlpha: () => true,
        vision: true,
        // The model is there and refuses the image, so the image, not the model, is the cause.
        onRequest: ({ body, model }) =>
          model === ALPHA && pngsIn(body) > 0
            ? new Response(
              JSON.stringify({ error: { message: `Model '${ALPHA}' is not available for image input`, type: "not_found_error" } }),
              { status: 404, headers: { "content-type": "application/json" } },
            )
            : null,
      });
      try {
        writeFileSync(join(run.workspace, "pixel.png"), solidPng(4, 4));
        await run.tmuxSession.sendText("MREC_IMAGE_INPUT_PROMPT @pixel.png please");
        const pane = await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_2_${ALPHA}`, TIMEOUT);
        expect(pane).toContain("so fx sent it again without the image");
        expect(pane).not.toContain("The provider rejected this request · press esc");
        expect(run.sent.map((call) => `${call.model}/${call.status}/${pngsIn(call.body)}`)).toEqual([
          `${ALPHA}/404/1`,
          `${ALPHA}/200/0`,
        ]);
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "a prompt Esc gives back after a 404 is the person's alone: a resend, an edit, and five rounds each send one instruction, two sends on purpose both stay, and a resume adds no copy",
    async () => {
      let denyAlpha = true;
      const run = await launchModelRecoveryTui("esc-gives-prompt-back-once", {
        denyAlpha: () => denyAlpha,
        catalogHasAlpha: () => true,
        relaunchable: true,
      });
      try {
        // Sent again unchanged: one copy, and no note of a stopped turn.
        await run.tmuxSession.sendText("MREC_ONCE_UNCHANGED");
        await waitForModelRejection(run, ALPHA);
        await cancelAndExpectPrompt(run, "MREC_ONCE_UNCHANGED");
        denyAlpha = false;
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_2_${ALPHA}`, TIMEOUT);
        expect(userCopies(run.sent[1]!.body, "MREC_ONCE_UNCHANGED")).toBe(1);
        expect(interruptionNotes(run.sent[1]!.body)).toBe(0);

        // Replaced before it goes again: only the final instruction goes.
        denyAlpha = true;
        await run.tmuxSession.sendText("MREC_ONCE_DELETE_THE_MODULE");
        await waitForModelRejection(run, ALPHA);
        await cancelAndExpectPrompt(run, "MREC_ONCE_DELETE_THE_MODULE");
        await clearComposer(run);
        denyAlpha = false;
        await run.tmuxSession.sendText("MREC_ONCE_INVESTIGATE_ONLY");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_4_${ALPHA}`, TIMEOUT);
        expect(userCopies(run.sent[3]!.body, "MREC_ONCE_DELETE_THE_MODULE")).toBe(0);
        expect(userCopies(run.sent[3]!.body, "MREC_ONCE_INVESTIGATE_ONLY")).toBe(1);
        expect(userCopies(run.sent[3]!.body, "MREC_ONCE_UNCHANGED")).toBe(1);

        // Five rounds of a 404 and Esc leave one instruction.
        denyAlpha = true;
        await run.tmuxSession.sendText("MREC_ONCE_FIVE_ROUNDS");
        for (let round = 1; round <= 5; round++) {
          await waitForModelRejection(run, ALPHA);
          await cancelAndExpectPrompt(run, "MREC_ONCE_FIVE_ROUNDS");
          if (round === 5) denyAlpha = false;
          const before = run.sent.length;
          await run.tmuxSession.sendKeys("Enter");
          await run.tmuxSession.waitForPane(() => run.sent.length === before + 1, TIMEOUT);
        }
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_10_${ALPHA}`, TIMEOUT);
        expect(userCopies(run.sent[9]!.body, "MREC_ONCE_FIVE_ROUNDS")).toBe(1);
        expect(interruptionNotes(run.sent[9]!.body)).toBe(0);

        // The same prompt sent on purpose in two turns stays twice.
        await run.tmuxSession.sendText("MREC_ONCE_ON_PURPOSE");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_11_${ALPHA}`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_ONCE_ON_PURPOSE");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_12_${ALPHA}`, TIMEOUT);
        expect(userCopies(run.sent[11]!.body, "MREC_ONCE_ON_PURPOSE")).toBe(2);

        // A resume brings back no given-back prompt and sends each
        // instruction as the conversation kept it.
        const id = rootSessionIds(run.home)[0]!;
        await run.end("close");
        await run.reopen(id);
        expect(hasEmptyComposer(await run.tmuxSession.capturePane())).toBe(true);
        await run.tmuxSession.sendText("MREC_ONCE_AFTER_RESUME");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_13_${ALPHA}`, TIMEOUT);
        const resumed = run.sent[12]!.body;
        const counts = ["MREC_ONCE_UNCHANGED", "MREC_ONCE_DELETE_THE_MODULE", "MREC_ONCE_INVESTIGATE_ONLY", "MREC_ONCE_FIVE_ROUNDS", "MREC_ONCE_ON_PURPOSE"].map(
          (marker) => `${marker}=${userCopies(resumed, marker)}`,
        );
        expect(counts).toEqual([
          "MREC_ONCE_UNCHANGED=1",
          "MREC_ONCE_DELETE_THE_MODULE=0",
          "MREC_ONCE_INVESTIGATE_ONLY=1",
          "MREC_ONCE_FIVE_ROUNDS=1",
          "MREC_ONCE_ON_PURPOSE=2",
        ]);
        expect(interruptionNotes(resumed)).toBe(0);
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 8,
  );

  for (const how of ["crash", "close"] as const) {
    test.skipIf(!tmuxAvailable())(
      `a ${how} right after Esc on a 404 brings the prompt back once at the reopen, sends nothing on its own, and a resend carries one copy`,
      async () => {
        let denyAlpha = true;
        const run = await launchModelRecoveryTui(`esc-then-${how}`, {
          denyAlpha: () => denyAlpha,
          catalogHasAlpha: () => true,
          relaunchable: true,
        });
        try {
          const prompt = `MREC_REOPEN_AFTER_ESC_${how.toUpperCase()}`;
          await run.tmuxSession.sendText(prompt);
          await waitForModelRejection(run, ALPHA);
          await cancelAndExpectPrompt(run, prompt);
          const id = rootSessionIds(run.home)[0]!;
          await run.end(how);
          denyAlpha = false;
          await run.reopen(id);
          const pane = await run.tmuxSession.waitForPane((p) => lastComposerLine(p)?.includes(prompt) ?? false, TIMEOUT);
          // The given-back turn left the conversation, so only the composer shows the prompt.
          expect(pane.split("\n").filter((row) => row.includes(prompt))).toHaveLength(1);
          expect(run.sent).toHaveLength(1);
          await run.tmuxSession.sendKeys("Enter");
          await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_2_${ALPHA}`, TIMEOUT);
          expect(userCopies(run.sent[1]!.body, prompt)).toBe(1);
          expect(interruptionNotes(run.sent[1]!.body)).toBe(0);
        } finally {
          await run.cleanup();
        }
      },
      TIMEOUT * 4,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "a provider refusal gives the prompt back once: a resend carries one copy and no note of a stopped turn",
    async () => {
      let refuse = true;
      const run = await launchModelRecoveryTui("refusal-gives-back-once", {
        denyAlpha: () => false,
        catalogHasAlpha: () => true,
        onRequest: () => {
          if (!refuse) return undefined;
          refuse = false;
          return fakeGatewaySse([
            { type: "error", error: { code: "cyber_policy", message: CYBER_POLICY_REFUSAL, statusCode: 400 } },
            { type: "finish", finishReason: { unified: "error" } },
          ]);
        },
      });
      try {
        await run.tmuxSession.sendText("MREC_REFUSED_ONCE");
        await run.tmuxSession.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, " ").includes("The provider refused the request") &&
            (lastComposerLine(pane)?.includes("MREC_REFUSED_ONCE") ?? false),
          TIMEOUT,
        );
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_2_${ALPHA}`, TIMEOUT);
        expect(userCopies(run.sent[1]!.body, "MREC_REFUSED_ONCE")).toBe(1);
        expect(interruptionNotes(run.sent[1]!.body)).toBe(0);
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "post-tool 404 via interactive picker runs tool once, plus Esc prompt/draft preservation and ordinary 400 / transient 503 / idle controls",
    async () => {
      let denyAlpha = false;
      let ordinaryBadRequest = false;
      let transientDropsLeft = 0;
      let toolPhase: "idle" | "emit_write" | "fail_step1" | "done" = "idle";
      let writeToolCalls = 0;
      const run = await launchModelRecoveryTui("design-b-picker-and-controls", {
        denyAlpha: () => denyAlpha,
        catalogHasAlpha: () => true,
        onRequest: ({ body, model }) => {
          if (toolPhase === "emit_write" && body.includes("MREC_B_TOOL_PROMPT")) {
            toolPhase = "fail_step1";
            writeToolCalls += 1;
            return fakeGatewayToolCall("call_write_once", "write_file", {
              path: "edited.txt",
              content: "ATLAS_TITLE_V1\n",
            });
          }
          if (toolPhase === "fail_step1" && model === ALPHA) {
            return modelNotFound(ALPHA);
          }
          if (toolPhase === "fail_step1" && model === BETA) {
            toolPhase = "done";
            return fakeGatewayFinalText("POST_TOOL_RESUMED_ON_BETA");
          }
          if (ordinaryBadRequest) {
            ordinaryBadRequest = false;
            return new Response(
              JSON.stringify({ error: { message: "unsupported parameter" } }),
              { status: 400, headers: { "content-type": "application/json" } },
            );
          }
          if (transientDropsLeft > 0) {
            transientDropsLeft -= 1;
            return new Response("upstream unavailable", { status: 503 });
          }
          return undefined;
        },
      });
      try {
        // Control 1: idle switch works cleanly.
        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        await run.tmuxSession.waitForText(`Switched to ${BETA} (`, TIMEOUT);
        await run.tmuxSession.sendText("MREC_B_IDLE");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_1_${BETA}`, TIMEOUT);
        await run.tmuxSession.sendText(`/model ${ALPHA} low normal`);
        await run.tmuxSession.waitForText(`Switched to ${ALPHA} (`, TIMEOUT);

        // Control 2: ordinary HTTP 400 non-model rejection + /model switch does NOT auto-resume and keeps canonical notice/status.
        ordinaryBadRequest = true;
        await run.tmuxSession.sendText("MREC_B_ORDINARY_400");
        await run.tmuxSession.waitForText("The provider rejected this request · press esc", TIMEOUT);
        const callsBeforeOrdinarySwitch = run.sent.length;
        await run.tmuxSession.sendText(`/model ${BETA} low normal`);
        await run.tmuxSession.waitForPane(
          (pane) =>
            pane.includes(`Next turn will use ${BETA} (`) &&
            pane.includes("The provider rejected this request · press esc"),
          TIMEOUT,
        );
        expect(run.sent).toHaveLength(callsBeforeOrdinarySwitch);
        await run.tmuxSession.sendKeys("Escape");
        const afterOrdinaryEsc = await run.tmuxSession.waitForPane(
          (pane) =>
            !pane.includes("The provider rejected this request · press esc") &&
            pane.includes("Cancelled") &&
            hasEmptyComposer(pane),
          TIMEOUT,
        );
        expect(lastComposerLine(afterOrdinaryEsc)).not.toContain("MREC_B_ORDINARY_400");
        await run.tmuxSession.sendText(`/model ${ALPHA} low normal`);
        await run.tmuxSession.waitForText(`Switched to ${ALPHA} (`, TIMEOUT);

        // Control 3: transient 503 recovers normally without model-missing treatment.
        transientDropsLeft = 1;
        await run.tmuxSession.sendText("MREC_B_TRANSIENT");
        await run.tmuxSession.waitForReplyAndTurnEnd(`REPLY_4_${ALPHA}`, TIMEOUT);

        // Post-tool 404 recovery via interactive /model picker: step 0 writes edited.txt ONCE,
        // step 1 hits 404 on ALPHA, interactive pick of BETA finishes step 1 WITHOUT re-running write_file!
        toolPhase = "emit_write";
        const callsBeforeToolTurn = run.sent.length;
        await run.tmuxSession.sendText("MREC_B_TOOL_PROMPT");
        await run.tmuxSession.waitForAllText(
          [`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"],
          TIMEOUT,
        );
        expect(writeToolCalls).toBe(1);
        const editedPath = join(run.workspace, "edited.txt");
        expect(readFileSync(editedPath, "utf8")).toBe("ATLAS_TITLE_V1\n");
        expect(run.sent).toHaveLength(callsBeforeToolTurn + 2);
        // Append a sentinel line after step 0's write so any replay of write_file
        // during recovery would overwrite it.
        writeFileSync(editedPath, "ATLAS_TITLE_V1\nSENTINEL_AFTER_404\n");

        // Pick BETA via the interactive /model picker with positive stage waits
        // so no stray Enter can land on an empty composer after the picker closes.
        await run.tmuxSession.sendText("/model");
        await run.tmuxSession.waitForAllText(["esc close", BETA], TIMEOUT);
        await run.tmuxSession.sendLiteral("model-beta");
        await run.tmuxSession.waitForAllText(["esc close", BETA], TIMEOUT);
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(
          (pane) => (lastComposerLine(pane)?.includes(`/model ${BETA}`) ?? false) && pane.includes("high"),
          TIMEOUT,
        );
        const effortLine = lastComposerLine(await run.tmuxSession.capturePane()) ?? "";
        await run.tmuxSession.sendKeys("Enter");
        await run.tmuxSession.waitForPane(
          (pane) => ((lastComposerLine(pane) ?? "") !== effortLine) && pane.includes("fast"),
          TIMEOUT,
        );
        await run.tmuxSession.sendKeys("Enter");
        const postToolPane = await run.tmuxSession.waitForReplyAndTurnEnd("POST_TOOL_RESUMED_ON_BETA", TIMEOUT);
        expect(postToolPane).toContain(`Continuing with ${BETA} (`);
        expect(writeToolCalls).toBe(1);
        expect(readFileSync(editedPath, "utf8")).toBe("ATLAS_TITLE_V1\nSENTINEL_AFTER_404\n");
        expect(run.sent.slice(callsBeforeToolTurn).map((c) => `${c.model}/${c.status}`)).toEqual([
          `${ALPHA}/200`,
          `${ALPHA}/404`,
          `${BETA}/200`,
        ]);
        const resumedPayload = parseGatewayRequest(run.sent.at(-1)!.body);
        const hasToolResult = resumedPayload.prompt.some(
          (message) =>
            message.role === "tool" &&
            Array.isArray(message.content) &&
            message.content.some((part) => (part as { toolCallId?: string }).toolCallId === "call_write_once"),
        );
        expect(hasToolResult).toBe(true);

        // Esc on step-0 404 keeps prompt in empty composer and never overwrites an existing draft.
        denyAlpha = true;
        await run.tmuxSession.sendText(`/model ${ALPHA} low normal`);
        await run.tmuxSession.waitForText(`Switched to ${ALPHA} (`, TIMEOUT);

        const escPrompt = "MREC_B_ESC_KEEP_PROMPT";
        await run.tmuxSession.sendText(escPrompt);
        await run.tmuxSession.waitForText("The provider rejected this request · press esc", TIMEOUT);
        await run.tmuxSession.sendKeys("Escape");
        await run.tmuxSession.waitForPane(
          (pane) =>
            !pane.includes("The provider rejected this request · press esc") &&
            pane.includes("Cancelled") &&
            (lastComposerLine(pane)?.includes(escPrompt) ?? false),
          TIMEOUT,
        );
        await run.tmuxSession.sendKeys("C-u");
        await run.tmuxSession.waitForPane((pane) => hasEmptyComposer(pane), TIMEOUT);

        // A draft typed during a 404 wait stays when Esc ends it, and the
        // given-back prompt follows it, so neither is lost.
        await run.tmuxSession.sendText("MREC_B_DRAFT_REJECTED");
        await run.tmuxSession.waitForText("The provider rejected this request · press esc", TIMEOUT);
        await run.tmuxSession.sendLiteral("KEEP_EXISTING_DRAFT");
        await run.tmuxSession.waitForPane((pane) => lastComposerLine(pane)?.includes("KEEP_EXISTING_DRAFT") ?? false, TIMEOUT);
        await run.tmuxSession.sendKeys("Escape");
        // The transcript echoes the rejected prompt with the composer glyph and
        // still shows "Cancelled" from the previous cancel, so wait until the
        // given-back prompt actually lands on the live composer's last row.
        const afterDraftEsc = await run.tmuxSession.waitForPane(
          (pane) =>
            !pane.includes("The provider rejected this request · press esc") &&
            pane.includes("Cancelled") &&
            composerContains(pane, "KEEP_EXISTING_DRAFT") &&
            (lastComposerLine(pane)?.includes("MREC_B_DRAFT_REJECTED") ?? false),
          TIMEOUT,
        );
        // The transcript shows the rejected prompt above; the composer's rows are the last ones.
        const composerRows = afterDraftEsc.split("\n").filter(isComposerLine);
        expect(composerRows.findLastIndex((row) => row.includes("KEEP_EXISTING_DRAFT"))).toBeLessThan(
          composerRows.findLastIndex((row) => row.includes("MREC_B_DRAFT_REJECTED")),
        );

        // Every request stayed on the original synthetic login and team.
        for (const call of run.sent) {
          expect(call.login).toBe(SYNTH_LOGIN_LABEL);
          expect(call.team).toBe(FX_LOGIN_TEAM_ID);
        }
        expect(readFileSync(run.stderrPath, "utf8")).toBe("");
      } finally {
        await run.cleanup();
      }
    },
    TIMEOUT * 4,
  );

  test.skipIf(!tmuxAvailable())(
    "refresh-due fx_login during definitive 404 wait refreshes and resumes for known account_id, and stops with prompt restore and its reason for an unverifiable legacy token rotation",
    async () => {
      const cases = [
        {
          name: "known",
          accountId: "acct_x1" as string | undefined,
          initialToken: "tok-initial-known-1",
          refreshedToken: (count: number) => `tok-refreshed-known-${count}`,
          prompt: "MREC_REFRESH_KNOWN_ACCT",
          sendsRefreshed: true,
        },
        {
          name: "legacy",
          accountId: undefined as string | undefined,
          initialToken: "tok-initial-legacy-1",
          refreshedToken: (count: number) => `tok-unverifiable-legacy-${count}`,
          prompt: "MREC_REFRESH_LEGACY_FAIL_CLOSED",
          sendsRefreshed: false,
        },
      ];

      for (const tc of cases) {
        const dir = realpathSync(mkdtempSync(join(tmpdir(), `fx-model-recovery-refresh-${tc.name}-`)));
        const home = join(dir, "home");
        const workspace = join(dir, "workspace");
        const stderrPath = join(dir, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: ALPHA, auto_upgrade: false }));

        const issuer = startFakeIssuer({ refresh: tc.refreshedToken });
        // Leave enough margin for slow CI startup so request 1 is fresh before crossing the 60s skew.
        const refreshDueAtMs = Date.now() + 6_000;
        if (tc.accountId) {
          signInKeyedFxLogin(home, {
            issuer: issuer.issuerUrl,
            client_id: "test-client",
            access_token: tc.initialToken,
            refresh_token: "seeded-refresh-token",
            expires_at_ms: refreshDueAtMs + 60_000,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
            team_id: FX_LOGIN_TEAM_ID,
            team_slug: "example-team",
            account_id: tc.accountId,
          });
        } else {
          writeFxLogin(home, issuer.issuerUrl, tc.initialToken, {
            expiresAtMs: refreshDueAtMs + 60_000,
          });
        }

        const sent: Array<{ model: string; team: string; token: string; status: number }> = [];
        const host = startDynamicFakeGateway(
          async () => {
            const req = host.requests.at(-1)!;
            const model = req.headers.get("ai-language-model-id") ?? "";
            const team = req.headers.get("x-vercel-ai-gateway-team") ?? "";
            const token = bearer(req.headers);
            if (model === ALPHA) {
              sent.push({ model, team, token, status: 404 });
              return modelNotFound(ALPHA);
            }
            sent.push({ model, team, token, status: 200 });
            return fakeGatewayFinalText(`REFRESHED_RECOVERY_${model}`);
          },
          { models: () => [modelEntry(ALPHA), modelEntry(BETA)], classifierDecision: "clear" },
        );

        const session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --model ${shellQuote(ALPHA)}`,
          cwd: workspace,
          width: 140,
          height: 36,
          isolated: true,
          stderrPath,
          env: {
            HOME: home,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_PERMISSION_MODE: "yolo",
            FX_GATEWAY_BASE_URL: host.baseUrl,
            FX_GATEWAY_CHAT_URL: host.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            NO_COLOR: "1",
          },
        });
        try {
          await session.waitForStableComposer(TIMEOUT);
          await session.sendText(tc.prompt);
          await session.waitForAllText(
            [`Model '${ALPHA}' not found`, "The provider rejected this request · press esc"],
            TIMEOUT,
          );
          expect(issuer.refreshes.length).toBe(0);
          expect(sent).toEqual([{ model: ALPHA, team: FX_LOGIN_TEAM_ID, token: tc.initialToken, status: 404 }]);

          await session.waitForPane(() => Date.now() >= refreshDueAtMs + 500, TIMEOUT);
          await session.sendText(`/model ${BETA} low normal`);

          if (tc.sendsRefreshed) {
            const resumedPane = await session.waitForReplyAndTurnEnd(`REFRESHED_RECOVERY_${BETA}`, TIMEOUT);
            expect(resumedPane).toContain(`Continuing with ${BETA} (`);
            expect(issuer.refreshes.length).toBe(1);
            expect(sent).toEqual([
              { model: ALPHA, team: FX_LOGIN_TEAM_ID, token: tc.initialToken, status: 404 },
              { model: BETA, team: FX_LOGIN_TEAM_ID, token: "tok-refreshed-known-1", status: 200 },
            ]);
          } else {
            // The issuer names no account for either token, so fx cannot
            // prove the rotated login is the turn's account, nor that a 401
            // on the turn's own token would renew to it: the turn stops,
            // says why, and the prompt goes back to the composer.
            const stopped = await session.waitForPane(
              (pane) =>
                pane.includes("fx could not confirm the login's account, so this turn stopped.") &&
                (lastComposerLine(pane)?.includes(tc.prompt) ?? false),
              TIMEOUT,
            );
            expect(stopped).toContain("Your prompt is back in the composer. Send it again to continue.");
            expect(issuer.refreshes.length).toBe(1);
            expect(sent).toEqual([{ model: ALPHA, team: FX_LOGIN_TEAM_ID, token: tc.initialToken, status: 404 }]);
          }
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          await session.kill();
          host.stop();
          issuer.stop();
          rmSync(dir, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT * 4,
  );
});

describe("steering during read-only provider search", () => {
  const ABORT_WAIT_MS = TIMEOUT;
  const STOP_FINISH = [{ type: "finish", finishReason: { unified: "stop", raw: "stop" } }];

  type SteerCaseOptions = {
    prompt: string;
    steering: string;
    finalText: string;
    initialEvents: Record<string, unknown>[];
    releaseEvents?: Record<string, unknown>[];
    setup?: (workspace: string) => void;
    waitReady: (ctx: {
      tui: TmuxSession;
      tracePath: string;
    }) => Promise<void>;
  };

  function providerSearchStart(
    toolName: string,
    callId: string,
    query: string,
  ): Record<string, unknown>[] {
    return [
      { type: "tool-input-start", id: callId, toolName, providerExecuted: true },
      { type: "tool-input-delta", id: callId, delta: JSON.stringify({ query }) },
      { type: "tool-input-end", id: callId },
      { type: "tool-call", toolCallId: callId, toolName, input: { query }, providerExecuted: true },
    ];
  }

  function hasTrace(tracePath: string, needle: string): boolean {
    return existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(needle);
  }

  async function withSteerSession(
    opts: SteerCaseOptions,
    body: (ctx: {
      tui: TmuxSession;
      hold: HoldState;
      host: ReturnType<typeof startDynamicFakeGateway>;
      workspace: string;
      tracePath: string;
      stderrPath: string;
    }) => Promise<void>,
  ): Promise<void> {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steer-search-")));
    const home = join(dir, "home");
    const fxHome = join(home, ".fx");
    const workspace = join(dir, "workspace");
    const stderrPath = join(dir, "stderr.log");
    const tracePath = join(dir, "trace.log");
    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    opts.setup?.(workspace);
    writeFileSync(join(fxHome, "settings.json"), "{}");

    const hold: HoldState = { started: false, cancelled: false };
    let requestIndex = 0;
    const host = startDynamicFakeGateway(() => {
      requestIndex += 1;
      if (requestIndex === 1) {
        return heldGatewayResponse(hold, opts.initialEvents, opts.releaseEvents ?? STOP_FINISH);
      }
      return fakeGatewayFinalText(opts.finalText);
    });

    let tui: TmuxSession | null = null;
    try {
      tui = await TmuxSession.create({
        cwd: workspace,
        width: 120,
        height: 34,
        isolated: true,
        stderrPath,
        env: {
          HOME: home,
          FX_HOME: fxHome,
          AI_GATEWAY_API_KEY: "fake-steering-search-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: host.baseUrl,
          FX_GATEWAY_CHAT_URL: host.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${host.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
          FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
          FX_MODEL: MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "agent,gateway,sse,stream,tool,worker,input,interrupt",
        },
      });
      await tui.waitForStableComposer(TIMEOUT);
      await tui.sendText(opts.prompt);
      await waitForCondition(() => host.requests.length >= 1 && hold.started, "held initial request");
      await opts.waitReady({ tui, tracePath });
      await body({ tui, hold, host, workspace, tracePath, stderrPath });
    } finally {
      hold.release?.();
      if (tui) await tui.kill();
      host.stop();
      rmSync(dir, { recursive: true, force: true });
    }
  }

  async function expectAbortsBeforeRelease(opts: SteerCaseOptions): Promise<void> {
    await withSteerSession(opts, async ({ tui, hold, host, stderrPath }) => {
      await tui.sendText(opts.steering);
      let abortedBeforeRelease = false;
      try {
        await waitForCondition(
          () => hold.cancelled,
          "held stream cancellation after steering",
          ABORT_WAIT_MS,
        );
        abortedBeforeRelease = true;
      } catch {
        // Release the held stream so the assertion fails cleanly instead of leaving the request open.
        hold.release?.();
      }
      expect(abortedBeforeRelease).toBe(true);
      await waitForCondition(() => host.requests.length >= 2, "steered follow-up request");
      const nextBody = host.requests[1]!.body;
      const promptText = contentText(parseGatewayRequest(nextBody).prompt);
      const steeringInner = promptText.match(/<user_steering>([\s\S]*?)<\/user_steering>/)?.[1] ?? "";
      const steeringLines = steeringInner.split("\n").map((line) => line.trim());
      expect(steeringLines).toContain(opts.steering);
      await tui.waitForReplyAndTurnEnd(opts.finalText, TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    });
  }

  test.skipIf(!tmuxAvailable())(
    "short non-blank steering aborts a held plain-text stream before end of stream",
    async () => {
      await expectAbortsBeforeRelease({
        prompt: "Begin a plain-text reply.",
        steering: "y",
        finalText: "PLAIN_STEER_COMPLETE",
        initialEvents: [
          { type: "text-start", id: "plain_1" },
          { type: "text-delta", id: "plain_1", delta: "HOLD_PLAIN_TEXT " },
        ],
        waitReady: async ({ tui }) => {
          await tui.waitForText("HOLD_PLAIN_TEXT", TIMEOUT);
        },
      });
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering waits for the tool boundary during a local write_file input stream",
    async () => {
      const steering = "STEER_AFTER_WRITE";
      const finalText = "WRITE_STEER_COMPLETE";
      await withSteerSession(
        {
          prompt: "Write draft.txt now.",
          steering,
          finalText,
          initialEvents: [
            { type: "tool-input-start", id: "write_1", toolName: "write_file" },
            { type: "tool-input-delta", id: "write_1", delta: '{"path":"draft.txt","content":"hello' },
          ],
          releaseEvents: [
            { type: "tool-input-delta", id: "write_1", delta: ' world"}' },
            { type: "tool-input-end", id: "write_1" },
            {
              type: "tool-call",
              toolCallId: "write_1",
              toolName: "write_file",
              input: { path: "draft.txt", content: "hello world" },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ],
          waitReady: async ({ tui }) => {
            await tui.waitForText("Writing draft.txt", TIMEOUT);
          },
        },
        async ({ tui, hold, host, workspace, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.length >= 2, "post-write steered request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          expect(readFileSync(join(workspace, "draft.txt"), "utf8")).toBe("hello world");
          const nextBody = host.requests[1]!.body;
          expect(nextBody).toContain("<user_steering>");
          expect(nextBody.indexOf("write_1")).toBeGreaterThanOrEqual(0);
          expect(nextBody.indexOf(steering)).toBeGreaterThan(nextBody.indexOf("write_1"));
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering does not abort a held stream during provider-executed code_execution",
    async () => {
      const steering = "STEER_AFTER_CODE";
      const finalText = "CODE_STEER_COMPLETE";
      await withSteerSession(
        {
          prompt: "Run provider code execution.",
          steering,
          finalText,
          initialEvents: [
            { type: "tool-input-start", id: "code_1", toolName: "code_execution", providerExecuted: true },
            { type: "tool-input-end", id: "code_1" },
            {
              type: "tool-call",
              toolCallId: "code_1",
              toolName: "code_execution",
              input: { code: "print(1 + 1)" },
              providerExecuted: true,
            },
          ],
          releaseEvents: [
            {
              type: "tool-result",
              toolCallId: "code_1",
              toolName: "code_execution",
              providerExecuted: true,
              result: { stdout: "2" },
            },
            { type: "text-start", id: "code_text" },
            { type: "text-delta", id: "code_text", delta: "CODE_OUTPUT_READY" },
            { type: "text-end", id: "code_text" },
            ...STOP_FINISH,
          ],
          waitReady: async ({ tracePath, tui }) => {
            await waitForCondition(
              () => hasTrace(tracePath, "event type=tool-call"),
              "code_execution tool-call SSE ingestion",
            );
            await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 200);
          },
        },
        async ({ tui, hold, host, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.length >= 2, "post-code follow-up request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          const nextBody = host.requests[1]!.body;
          expect(nextBody).toContain("<user_steering>");
          expect(nextBody.indexOf("CODE_OUTPUT_READY")).toBeGreaterThanOrEqual(0);
          expect(nextBody.indexOf(steering)).toBeGreaterThan(nextBody.indexOf("CODE_OUTPUT_READY"));
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering aborts a held stream during active provider-executed exa_search",
    async () => {
      await expectAbortsBeforeRelease({
        prompt: "Search for release notes.",
        steering: "STEER_NOW",
        finalText: "EXA_STEER_COMPLETE",
        initialEvents: providerSearchStart("exa_search", "search_exa_1", "release notes"),
        releaseEvents: [
          {
            type: "tool-result",
            toolCallId: "search_exa_1",
            toolName: "exa_search",
            providerExecuted: true,
            result: { results: [] },
          },
          ...STOP_FINISH,
        ],
        waitReady: async ({ tui, tracePath }) => {
          await waitForCondition(() => hasTrace(tracePath, "event type=tool-call"), "exa_search tool-call SSE ingestion");
          await tui.waitForText("Searching", TIMEOUT);
        },
      });
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering aborts trailing plain text after a completed provider-executed exa_search in the same step",
    async () => {
      await expectAbortsBeforeRelease({
        prompt: "Search and summarize release notes.",
        steering: "STEER_AFTER_SEARCH",
        finalText: "AFTER_SEARCH_STEER_COMPLETE",
        initialEvents: [
          ...providerSearchStart("exa_search", "search_exa_done", "release summary"),
          {
            type: "tool-result",
            toolCallId: "search_exa_done",
            toolName: "exa_search",
            providerExecuted: true,
            result: { results: [{ title: "Release", url: "https://example.org/release" }] },
          },
          { type: "text-start", id: "after_search_text" },
          { type: "text-delta", id: "after_search_text", delta: "PARTIAL_TEXT " },
        ],
        waitReady: async ({ tui }) => {
          await tui.waitForText("PARTIAL_TEXT", TIMEOUT);
        },
      });
    },
    TIMEOUT * 2,
  );

  for (const toolName of ["web_search", "perplexity_search", "parallel_search"] as const) {
    test.skipIf(!tmuxAvailable())(
      `steering aborts a held stream during active provider-executed ${toolName}`,
      async () => {
        const callId = `search_${toolName}_1`;
        await expectAbortsBeforeRelease({
          prompt: `Run ${toolName} for release notes.`,
          steering: `STEER_${toolName.toUpperCase()}`,
          finalText: `${toolName.toUpperCase()}_STEER_COMPLETE`,
          initialEvents: providerSearchStart(toolName, callId, "release notes"),
          releaseEvents: [
            {
              type: "tool-result",
              toolCallId: callId,
              toolName,
              providerExecuted: true,
              result: { results: [] },
            },
            ...STOP_FINISH,
          ],
          waitReady: async ({ tui, tracePath }) => {
            await waitForCondition(() => hasTrace(tracePath, "event type=tool-call"), `${toolName} tool-call SSE ingestion`);
            await tui.waitForText("Searching", TIMEOUT);
          },
        });
      },
      TIMEOUT * 2,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "steering waits and preserves write_file when exa_search and write_file share a reply",
    async () => {
      const steering = "STEER_MIXED_WRITE";
      const finalText = "MIXED_WRITE_STEER_COMPLETE";
      await withSteerSession(
        {
          prompt: "Search and write mixed.txt.",
          steering,
          finalText,
          initialEvents: [
            ...providerSearchStart("exa_search", "mix_search_1", "release notes"),
            {
              type: "tool-result",
              toolCallId: "mix_search_1",
              toolName: "exa_search",
              providerExecuted: true,
              result: { results: [] },
            },
            { type: "tool-input-start", id: "mix_write_1", toolName: "write_file" },
            { type: "tool-input-delta", id: "mix_write_1", delta: '{"path":"mixed.txt","content":"kept' },
          ],
          releaseEvents: [
            { type: "tool-input-delta", id: "mix_write_1", delta: ' value"}' },
            { type: "tool-input-end", id: "mix_write_1" },
            {
              type: "tool-call",
              toolCallId: "mix_write_1",
              toolName: "write_file",
              input: { path: "mixed.txt", content: "kept value" },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ],
          waitReady: async ({ tui }) => {
            await tui.waitForText("Writing mixed.txt", TIMEOUT);
          },
        },
        async ({ tui, hold, host, workspace, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.length >= 2, "post-mixed-write steered request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          expect(readFileSync(join(workspace, "mixed.txt"), "utf8")).toBe("kept value");
          const nextBody = host.requests[1]!.body;
          expect(nextBody).toContain("<user_steering>");
          expect(nextBody.indexOf("mix_write_1")).toBeGreaterThanOrEqual(0);
          expect(nextBody.indexOf(steering)).toBeGreaterThan(nextBody.indexOf("mix_write_1"));
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering waits when exa_search and code_execution share a reply",
    async () => {
      const steering = "STEER_MIXED_CODE";
      const finalText = "MIXED_CODE_STEER_COMPLETE";
      await withSteerSession(
        {
          prompt: "Search and run code.",
          steering,
          finalText,
          initialEvents: [
            ...providerSearchStart("exa_search", "mix_search_2", "docs"),
            { type: "tool-input-start", id: "mix_code_1", toolName: "code_execution", providerExecuted: true },
            { type: "tool-input-end", id: "mix_code_1" },
            {
              type: "tool-call",
              toolCallId: "mix_code_1",
              toolName: "code_execution",
              input: { code: "print(2 + 2)" },
              providerExecuted: true,
            },
          ],
          releaseEvents: [
            {
              type: "tool-result",
              toolCallId: "mix_search_2",
              toolName: "exa_search",
              providerExecuted: true,
              result: { results: [] },
            },
            {
              type: "tool-result",
              toolCallId: "mix_code_1",
              toolName: "code_execution",
              providerExecuted: true,
              result: { stdout: "4" },
            },
            { type: "text-start", id: "mix_code_text" },
            { type: "text-delta", id: "mix_code_text", delta: "MIX_CODE_READY" },
            { type: "text-end", id: "mix_code_text" },
            ...STOP_FINISH,
          ],
          waitReady: async ({ tracePath, tui }) => {
            await waitForCondition(
              () => existsSync(tracePath) && (readFileSync(tracePath, "utf8").match(/event type=tool-call/g)?.length ?? 0) >= 2,
              "mixed exa_search and code_execution tool-call ingestion",
            );
            await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 200);
          },
        },
        async ({ tui, hold, host, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.length >= 2, "post-mixed-code steered request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          const nextBody = host.requests[1]!.body;
          expect(nextBody).toContain("<user_steering>");
          expect(nextBody.indexOf("MIX_CODE_READY")).toBeGreaterThanOrEqual(0);
          expect(nextBody.indexOf(steering)).toBeGreaterThan(nextBody.indexOf("MIX_CODE_READY"));
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering waits and preserves read_file during a local read_file input stream",
    async () => {
      const steering = "STEER_AFTER_READ";
      const finalText = "READ_STEER_COMPLETE";
      await withSteerSession(
        {
          prompt: "Read note.txt now.",
          steering,
          finalText,
          setup: (workspace) => writeFileSync(join(workspace, "note.txt"), "LOCAL_READ_SENTINEL"),
          initialEvents: [
            { type: "tool-input-start", id: "read_1", toolName: "read_file" },
            { type: "tool-input-delta", id: "read_1", delta: '{"path":"note' },
          ],
          releaseEvents: [
            { type: "tool-input-delta", id: "read_1", delta: '.txt"}' },
            { type: "tool-input-end", id: "read_1" },
            {
              type: "tool-call",
              toolCallId: "read_1",
              toolName: "read_file",
              input: { path: "note.txt" },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ],
          waitReady: async ({ tracePath, tui }) => {
            await waitForCondition(
              () => hasTrace(tracePath, "event type=tool-input-delta"),
              "local read_file tool-input-delta SSE ingestion",
            );
            await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 200);
          },
        },
        async ({ tui, hold, host, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.length >= 2, "post-read steered request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          const nextBody = host.requests[1]!.body;
          expect(nextBody).toContain("LOCAL_READ_SENTINEL");
          expect(nextBody).toContain("<user_steering>");
          expect(nextBody.indexOf("read_1")).toBeGreaterThanOrEqual(0);
          expect(nextBody.indexOf(steering)).toBeGreaterThan(nextBody.indexOf("read_1"));
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering waits during local web_search when providerExecuted is false",
    async () => {
      const steering = "STEER_AFTER_LOCAL_WS";
      const finalText = "LOCAL_WS_STEER_COMPLETE";
      await withSteerSession(
        {
          prompt: "Run local web_search.",
          steering,
          finalText,
          initialEvents: [
            { type: "tool-input-start", id: "local_ws_1", toolName: "web_search", providerExecuted: false },
            { type: "tool-input-delta", id: "local_ws_1", delta: '{"query":"local search query"}' },
            { type: "tool-input-end", id: "local_ws_1" },
            {
              type: "tool-call",
              toolCallId: "local_ws_1",
              toolName: "web_search",
              input: { query: "local search query" },
              providerExecuted: false,
            },
          ],
          releaseEvents: [
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ],
          waitReady: async ({ tui, tracePath }) => {
            await waitForCondition(() => hasTrace(tracePath, "event type=tool-call"), "local web_search tool-call ingestion");
            await tui.waitForText("Searching", TIMEOUT);
          },
        },
        async ({ tui, hold, host, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          const steeredReq = host.requests.find((req) => req.body.includes("<user_steering>") && req.body.includes(steering));
          expect(steeredReq).toBeDefined();
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "seeded outside fuzz across randomized SSE tool starts and 1..32-byte chunks matches steering contract",
    async () => {
      const FUZZ_SEED = 0x5eed7515;
      const CASE_COUNT = 12;
      const encoder = new TextEncoder();
      const keepAliveBytes = encoder.encode(": hold-fuzz-turn\n\n");

      function mulberry32(seed: number): () => number {
        let state = seed >>> 0;
        return () => {
          state = (state + 0x6d2b79f5) >>> 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
        };
      }

      const rng = mulberry32(FUZZ_SEED);
      const pick = <T,>(items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;

      type StartSpec = {
        name: string;
        callId: string;
        startProviderExecuted: unknown;
        providerExecutedCall: boolean;
        callProviderExecuted?: boolean;
        query?: string;
        fileName?: string;
        fileContent?: string;
        resultSentinel?: string;
      };

      const HOSTED_SEARCH_KINDS = ["exa_search", "perplexity_search", "parallel_search", "web_search_hosted"] as const;
      const ALL_KINDS = [
        ...HOSTED_SEARCH_KINDS,
        "web_search_false",
        "web_search_omitted",
        "code_execution",
        "write_file",
        "read_file",
        "malformed_exa",
        "malformed_web",
      ] as const;
      const MALFORMED_FLAGS: readonly unknown[] = ["yes", 1, null];

      const isProviderSearchAlias = (name: string): boolean =>
        name === "exa_search" || name === "perplexity_search" || name === "parallel_search";
      const isInterruptibleStart = (name: string, providerExecuted: unknown): boolean =>
        name.length > 0 &&
        (providerExecuted === undefined || providerExecuted === true) &&
        (isProviderSearchAlias(name) || (name === "web_search" && providerExecuted === true));

      let sawOneByteChunk = false;
      let sawSplitEventBoundary = false;

      function planChunks(payload: Uint8Array): number[] {
        const text = new TextDecoder().decode(payload);
        const forcedBreaks = new Set<number>();
        const firstSep = text.indexOf("\n\n");
        if (firstSep >= 0) forcedBreaks.add(firstSep + 1);
        const peIdx = text.indexOf("providerExecuted");
        if (peIdx >= 0) forcedBreaks.add(peIdx + 8);
        const sizes: number[] = [];
        let offset = 0;
        while (offset < payload.length) {
          let size = offset < 8 || rng() < 0.15 ? 1 : 1 + Math.floor(rng() * 32);
          for (const brk of forcedBreaks) {
            if (brk > offset && brk < offset + size) {
              size = brk - offset;
              if (firstSep >= 0 && brk === firstSep + 1) sawSplitEventBoundary = true;
            }
          }
          size = Math.min(size, payload.length - offset);
          if (size === 1) sawOneByteChunk = true;
          sizes.push(size);
          offset += size;
        }
        return sizes;
      }

      function heldChunkedResponse(
        state: HoldState,
        initialEvents: Record<string, unknown>[],
        releaseEvents: Record<string, unknown>[],
      ): Response {
        const initialBytes = encoder.encode(initialEvents.map((ev) => `data: ${JSON.stringify(ev)}\n\n`).join(""));
        const chunkSizes = planChunks(initialBytes);
        let chunkIndex = 0;
        let offset = 0;
        let timer: ReturnType<typeof setInterval> | undefined;
        let closed = false;

        const enqueueNext = (controller: ReadableStreamDefaultController<Uint8Array>) => {
          if (closed) return;
          if (chunkIndex < chunkSizes.length) {
            const size = chunkSizes[chunkIndex++]!;
            controller.enqueue(initialBytes.subarray(offset, offset + size));
            offset += size;
          }
          if (chunkIndex >= chunkSizes.length && !timer) {
            controller.enqueue(keepAliveBytes);
            timer = setInterval(() => {
              if (!closed) controller.enqueue(keepAliveBytes);
            }, 50);
          }
        };

        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              state.started = true;
              state.release = () => {
                if (closed) return;
                closed = true;
                if (timer) clearInterval(timer);
                if (offset < initialBytes.length) controller.enqueue(initialBytes.subarray(offset));
                for (const ev of releaseEvents) {
                  controller.enqueue(encoder.encode(`data: ${JSON.stringify(ev)}\n\n`));
                }
                controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                controller.close();
              };
              enqueueNext(controller);
            },
            pull(controller) {
              enqueueNext(controller);
            },
            cancel() {
              closed = true;
              state.cancelled = true;
              if (timer) clearInterval(timer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      }

      type ActiveTurn = {
        prompt: string;
        finalText: string;
        held: boolean;
        hold: HoldState;
        initialEvents: Record<string, unknown>[];
        releaseEvents: Record<string, unknown>[];
      };

      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-steer-fuzz-")));
      const home = join(dir, "home");
      const fxHome = join(home, ".fx");
      const workspace = join(dir, "workspace");
      const stderrPath = join(dir, "stderr.log");
      const tracePath = join(dir, "trace.log");
      mkdirSync(fxHome, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(fxHome, "settings.json"), "{}");

      let activeTurn: ActiveTurn | null = null;
      const host = startDynamicFakeGateway((raw) => {
        if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Fuzz title");
        if (activeTurn && raw.includes(activeTurn.prompt) && !activeTurn.held) {
          activeTurn.held = true;
          return heldChunkedResponse(activeTurn.hold, activeTurn.initialEvents, activeTurn.releaseEvents);
        }
        if (activeTurn && !raw.includes("<user_steering>") && raw.includes("local_ws_query_")) {
          return fakeGatewayFinalText("LOCAL_WS_SUBRESULT");
        }
        return fakeGatewayFinalText(activeTurn?.finalText ?? "FUZZ_IDLE");
      });

      const countIn = (haystack: string, needle: string): number => haystack.split(needle).length - 1;
      let tui: TmuxSession | null = null;
      let abortCount = 0;
      let holdCount = 0;

      try {
        tui = await TmuxSession.create({
          cwd: workspace,
          width: 120,
          height: 34,
          isolated: true,
          stderrPath,
          env: {
            HOME: home,
            FX_HOME: fxHome,
            AI_GATEWAY_API_KEY: "fake-steering-fuzz-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_PERMISSION_MODE: "yolo",
            FX_GATEWAY_BASE_URL: host.baseUrl,
            FX_GATEWAY_CHAT_URL: host.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: host.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${host.baseUrl}/coding-agent/v1/models`,
            FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
            FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
            FX_MODEL: MODEL,
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "agent,gateway,sse,stream,tool,worker,input,interrupt",
          },
        });
        await tui.waitForStableComposer(TIMEOUT);

        for (let i = 0; i < CASE_COUNT; i += 1) {
          const count = 1 + Math.floor(rng() * 3);
          const abortPoolOnly = i === 0 || (i !== 1 && rng() < 0.4);
          const includeTrailingText = rng() < 0.5;
          const starts: StartSpec[] = [];
          for (let j = 0; j < count; j += 1) {
            const callId = `fuzz_${i}_${j}`;
            const kind = abortPoolOnly ? pick(HOSTED_SEARCH_KINDS) : pick(ALL_KINDS);
            if (kind === "exa_search" || kind === "perplexity_search" || kind === "parallel_search") {
              starts.push({ name: kind, callId, startProviderExecuted: true, providerExecutedCall: true, callProviderExecuted: true, query: `q_${i}_${j}` });
            } else if (kind === "web_search_hosted") {
              starts.push({ name: "web_search", callId, startProviderExecuted: true, providerExecutedCall: true, callProviderExecuted: true, query: `q_${i}_${j}` });
            } else if (kind === "web_search_false") {
              starts.push({ name: "web_search", callId, startProviderExecuted: false, providerExecutedCall: false, callProviderExecuted: false, query: `local_ws_query_${i}_${j}` });
            } else if (kind === "web_search_omitted") {
              starts.push({ name: "web_search", callId, startProviderExecuted: undefined, providerExecutedCall: false, query: `local_ws_query_${i}_${j}` });
            } else if (kind === "code_execution") {
              starts.push({ name: "code_execution", callId, startProviderExecuted: true, providerExecutedCall: true, callProviderExecuted: true, resultSentinel: `CODE_OUT_${i}_${j}` });
            } else if (kind === "write_file") {
              starts.push({ name: "write_file", callId, startProviderExecuted: undefined, providerExecutedCall: false, fileName: `fuzz_w_${i}_${j}.txt`, fileContent: `WRITTEN_${i}_${j}` });
            } else if (kind === "read_file") {
              const fileName = `fuzz_r_${i}_${j}.txt`;
              const fileContent = `READ_VAL_${i}_${j}`;
              writeFileSync(join(workspace, fileName), fileContent);
              starts.push({ name: "read_file", callId, startProviderExecuted: undefined, providerExecutedCall: false, fileName, fileContent });
            } else if (kind === "malformed_exa") {
              starts.push({ name: "exa_search", callId, startProviderExecuted: pick(MALFORMED_FLAGS), providerExecutedCall: true, callProviderExecuted: true, query: `mq_${i}_${j}` });
            } else {
              starts.push({ name: "web_search", callId, startProviderExecuted: pick(MALFORMED_FLAGS), providerExecutedCall: true, callProviderExecuted: true, query: `mq_${i}_${j}` });
            }
          }

          const shouldAbort = starts.every((s) => isInterruptibleStart(s.name, s.startProviderExecuted));
          const initialEvents: Record<string, unknown>[] = [];
          const releaseEvents: Record<string, unknown>[] = [];
          let expectedInitialStarts = 0;
          let expectedInitialDeltas = 0;
          let expectedInitialCalls = 0;
          const endMarker = `FUZZ_RELEASE_END_${i}`;
          const trailingMarker = `FUZZ_TRAIL_${i}`;

          for (const s of starts) {
            const startEv: Record<string, unknown> = { type: "tool-input-start", id: s.callId, toolName: s.name };
            if (s.startProviderExecuted !== undefined) startEv.providerExecuted = s.startProviderExecuted;
            initialEvents.push(startEv);
            expectedInitialStarts += 1;

            const inputObj = s.fileName && s.fileContent !== undefined && s.name === "write_file"
              ? { path: s.fileName, content: s.fileContent }
              : s.fileName
                ? { path: s.fileName }
                : s.name === "code_execution"
                  ? { code: `print("${s.resultSentinel}")` }
                  : { query: s.query ?? "q" };
            const serialized = JSON.stringify(inputObj);

            if (s.providerExecutedCall) {
              initialEvents.push({ type: "tool-input-delta", id: s.callId, delta: serialized });
              expectedInitialDeltas += 1;
              initialEvents.push({ type: "tool-input-end", id: s.callId });
              initialEvents.push({ type: "tool-call", toolCallId: s.callId, toolName: s.name, input: inputObj, providerExecuted: true });
              expectedInitialCalls += 1;
              releaseEvents.push({
                type: "tool-result",
                toolCallId: s.callId,
                toolName: s.name,
                providerExecuted: true,
                result: s.name === "code_execution" ? { stdout: s.resultSentinel } : { results: [] },
              });
            } else {
              const splitAt = Math.max(1, Math.floor(serialized.length / 2));
              initialEvents.push({ type: "tool-input-delta", id: s.callId, delta: serialized.slice(0, splitAt) });
              expectedInitialDeltas += 1;
              releaseEvents.push({ type: "tool-input-delta", id: s.callId, delta: serialized.slice(splitAt) });
              releaseEvents.push({ type: "tool-input-end", id: s.callId });
              const callEv: Record<string, unknown> = { type: "tool-call", toolCallId: s.callId, toolName: s.name, input: inputObj };
              if (s.callProviderExecuted !== undefined) callEv.providerExecuted = s.callProviderExecuted;
              releaseEvents.push(callEv);
            }
          }

          if (includeTrailingText) {
            initialEvents.push({ type: "text-start", id: `fuzz_txt_${i}` });
            initialEvents.push({ type: "text-delta", id: `fuzz_txt_${i}`, delta: `${trailingMarker} ` });
            releaseEvents.push({ type: "text-delta", id: `fuzz_txt_${i}`, delta: endMarker });
            releaseEvents.push({ type: "text-end", id: `fuzz_txt_${i}` });
          } else {
            releaseEvents.push({ type: "text-start", id: `fuzz_end_${i}` });
            releaseEvents.push({ type: "text-delta", id: `fuzz_end_${i}`, delta: endMarker });
            releaseEvents.push({ type: "text-end", id: `fuzz_end_${i}` });
          }

          const hasLocalCall = starts.some((s) => !s.providerExecutedCall);
          releaseEvents.push({
            type: "finish",
            finishReason: hasLocalCall ? { unified: "tool-calls", raw: "tool-calls" } : { unified: "stop", raw: "stop" },
          });

          const tag = String(i).padStart(2, "0");
          const prompt = `FUZZ_PROMPT_${tag}`;
          const steering = `FUZZ_STEER_${tag}`;
          const finalText = `FUZZ_DONE_${tag}`;
          const hold: HoldState = { started: false, cancelled: false };
          const reqStart = host.requests.length;
          const traceOffset = existsSync(tracePath) ? readFileSync(tracePath, "utf8").length : 0;
          activeTurn = { prompt, finalText, held: false, hold, initialEvents, releaseEvents };

          const hasSteeringLine = (body: string, line: string): boolean => {
            const text = contentText(parseGatewayRequest(body).prompt);
            for (const match of text.matchAll(/<user_steering>([\s\S]*?)<\/user_steering>/g)) {
              if ((match[1] ?? "").split("\n").map((entry) => entry.trim()).includes(line)) return true;
            }
            return false;
          };

          const desc = starts.map((s) => `${s.name}(${JSON.stringify(s.startProviderExecuted)})`).join("+");
          await tui.sendText(prompt);
          await waitForCondition(() => host.requests.length > reqStart && hold.started, `case ${i} (${desc}) start`);
          await waitForCondition(() => {
            if (!existsSync(tracePath)) return false;
            const slice = readFileSync(tracePath, "utf8").slice(traceOffset);
            return (
              countIn(slice, "event type=tool-input-start") >= expectedInitialStarts &&
              countIn(slice, "event type=tool-input-delta") >= expectedInitialDeltas &&
              countIn(slice, "event type=tool-call") >= expectedInitialCalls &&
              (!includeTrailingText || countIn(slice, "event type=text-delta") >= 1)
            );
          }, `case ${i} (${desc}) SSE ingestion`, TIMEOUT);

          if (includeTrailingText) {
            await tui.waitForText(trailingMarker, TIMEOUT);
          } else {
            await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 100);
          }

          await tui.sendText(steering);

          if (shouldAbort) {
            abortCount += 1;
            let aborted = false;
            try {
              await waitForCondition(() => hold.cancelled, `case ${i} (${desc}) abort`, ABORT_WAIT_MS);
              aborted = true;
            } catch {
              // Release the held stream so the assertion fails cleanly instead of leaving the request open.
              hold.release?.();
            }
            expect(aborted, `case ${i} (${desc}) expected immediate abort`).toBe(true);
            await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
            const followUps = host.requests.slice(reqStart + 1);
            const steeredReq = followUps.find((r) => hasSteeringLine(r.body, steering));
            expect(steeredReq, `case ${i} (${desc}) expected steered follow-up`).toBeDefined();
          } else {
            holdCount += 1;
            await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT, 100);
            expect(hold.cancelled, `case ${i} (${desc}) expected stream to stay held`).toBe(false);
            expect(host.requests.slice(reqStart), `case ${i} (${desc}) expected single request while held`).toHaveLength(1);

            hold.release?.();
            await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
            const followUps = host.requests.slice(reqStart + 1);
            const steeredReq = followUps.find((r) => hasSteeringLine(r.body, steering));
            expect(steeredReq, `case ${i} (${desc}) expected post-release steering delivery`).toBeDefined();
            const joinedBodies = followUps.map((r) => r.body).join("\n");
            for (const s of starts) {
              if (s.name === "write_file" && s.fileName && s.fileContent !== undefined) {
                expect(readFileSync(join(workspace, s.fileName), "utf8"), `case ${i} (${desc}) write_file preserved`).toBe(s.fileContent);
              } else if (s.name === "read_file" && s.fileContent !== undefined) {
                expect(joinedBodies, `case ${i} (${desc}) read_file result preserved`).toContain(s.fileContent);
              } else if (s.name === "code_execution") {
                expect(joinedBodies, `case ${i} (${desc}) code_execution preserved`).toContain(s.resultSentinel ?? s.callId);
              } else {
                expect(joinedBodies, `case ${i} (${desc}) tool call preserved`).toContain(s.callId);
              }
            }
          }
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        }

        expect(abortCount).toBeGreaterThanOrEqual(3);
        expect(holdCount).toBeGreaterThanOrEqual(6);
        expect(sawOneByteChunk).toBe(true);
        expect(sawSplitEventBoundary).toBe(true);
      } finally {
        activeTurn?.hold.release?.();
        if (tui) await tui.kill();
        host.stop();
        rmSync(dir, { recursive: true, force: true });
      }
    },
    TIMEOUT * 3,
  );

  for (const [label, badInput] of [["empty string", ""], ["malformed JSON", "{bad"]] as const) {
    test.skipIf(!tmuxAvailable())(
      `steering waits when web_search tool-call omits providerExecuted with ${label} input`,
      async () => {
        const steering = `STEER_WS_OMIT_${label === "empty string" ? "EMPTY" : "BAD"}`;
        const finalText = `WS_OMIT_${label === "empty string" ? "EMPTY" : "BAD"}_DONE`;
        await withSteerSession(
          {
            prompt: "Search with downgrade.",
            steering,
            finalText,
            initialEvents: [
              { type: "tool-input-start", id: "ws_down_1", toolName: "web_search", providerExecuted: true },
              { type: "tool-input-delta", id: "ws_down_1", delta: '{"query":"hi"}' },
              { type: "tool-input-end", id: "ws_down_1" },
              { type: "tool-call", toolCallId: "ws_down_1", toolName: "web_search", input: badInput },
            ],
            releaseEvents: [
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ],
            waitReady: async ({ tracePath, tui }) => {
              await waitForCondition(() => hasTrace(tracePath, "event type=tool-call"), "downgraded web_search tool-call");
              await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 100);
            },
          },
          async ({ tui, hold, host, stderrPath }) => {
            await tui.sendText(steering);
            await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
            expect(hold.cancelled).toBe(false);
            expect(host.requests).toHaveLength(1);

            hold.release?.();
            await waitForCondition(() => host.requests.some((req) => req.body.includes(steering)), "post-downgrade steering request");
            await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
            expect(readFileSync(stderrPath, "utf8")).toBe("");
          },
        );
      },
      TIMEOUT * 2,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "steering waits when an orphan tool-input-delta follows an exa_search start",
    async () => {
      const steering = "STEER_AFTER_ORPHAN_DELTA";
      const finalText = "ORPHAN_DELTA_STEER_DONE";
      await withSteerSession(
        {
          prompt: "Search then send orphan delta.",
          steering,
          finalText,
          initialEvents: [
            { type: "tool-input-start", id: "ex_orphan_1", toolName: "exa_search", providerExecuted: true },
            { type: "tool-input-delta", id: "unknown_orphan_1", delta: '{"path":"a.txt"}' },
          ],
          releaseEvents: [
            { type: "tool-input-delta", id: "ex_orphan_1", delta: '{"query":"hi"}' },
            { type: "tool-input-end", id: "ex_orphan_1" },
            { type: "tool-call", toolCallId: "ex_orphan_1", toolName: "exa_search", input: { query: "hi" }, providerExecuted: true },
            { type: "tool-result", toolCallId: "ex_orphan_1", toolName: "exa_search", providerExecuted: true, result: { results: [] } },
            ...STOP_FINISH,
          ],
          waitReady: async ({ tracePath, tui }) => {
            await waitForCondition(() => hasTrace(tracePath, "event type=tool-input-delta"), "orphan tool-input-delta ingestion");
            await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 100);
          },
        },
        async ({ tui, hold, host, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.some((req) => req.body.includes("<user_steering>") && req.body.includes(steering)), "post-orphan steered request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "steering waits when a startless code_execution tool-result follows an exa_search start",
    async () => {
      const steering = "STEER_AFTER_STARTLESS_CODE";
      const finalText = "STARTLESS_CODE_STEER_DONE";
      await withSteerSession(
        {
          prompt: "Search then send startless code result.",
          steering,
          finalText,
          initialEvents: [
            { type: "tool-input-start", id: "ex_sl_1", toolName: "exa_search", providerExecuted: true },
            { type: "tool-result", toolCallId: "ce_sl_1", toolName: "code_execution", providerExecuted: true, result: { stdout: "ok" } },
          ],
          releaseEvents: [...STOP_FINISH],
          waitReady: async ({ tracePath, tui }) => {
            await waitForCondition(() => hasTrace(tracePath, "event type=tool-result"), "startless code_execution tool-result ingestion");
            await tui.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT, 100);
          },
        },
        async ({ tui, hold, host, stderrPath }) => {
          await tui.sendText(steering);
          await tui.waitForSteadyPane((pane) => pane.includes(`┋ ${steering}`), TIMEOUT);
          expect(hold.cancelled).toBe(false);
          expect(host.requests).toHaveLength(1);

          hold.release?.();
          await waitForCondition(() => host.requests.some((req) => req.body.includes(steering)), "post-startless steering request");
          await tui.waitForReplyAndTurnEnd(finalText, TIMEOUT);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        },
      );
    },
    TIMEOUT * 2,
  );
});

describe.skipIf(!tmuxAvailable())("TUI streaming repetition recovery", () => {
  test(
    "a single Escape cancels a repeating-reply retry wait immediately",
    async () => {
      const encoder = new TextEncoder();
      const makeRepeatingResponse = (attempt: number): Response => {
        const unit = `TUI_REP_ESC_${attempt}_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH`;
        const frame = encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: `t_${attempt}`, delta: unit.repeat(2) })}\n\n`);
        let sent = 0;
        let cancelled = false;
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-start", id: `t_${attempt}` })}\n\n`));
          },
          pull(controller) {
            if (cancelled || sent >= 8_000) {
              try {
                controller.close();
              } catch {}
              return;
            }
            sent += 1;
            controller.enqueue(frame);
          },
          cancel() {
            cancelled = true;
          },
        });
        return new Response(stream, {
          status: 200,
          headers: { "content-type": "text/event-stream; charset=utf-8" },
        });
      };

      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-rep-esc-wait-",
        [
          // Three repeats reach the 4s backoff slot (try 4) so Escape lands cleanly during the wait.
          () => makeRepeatingResponse(1),
          () => makeRepeatingResponse(2),
          () => makeRepeatingResponse(3),
          (body) => {
            if (body.includes("Follow up after cancel.")) {
              return fakeGatewayFinalText("FOLLOW_UP_AFTER_ESC_OK");
            }
            return fakeGatewayFinalText("SHOULD_NOT_SEND_AFTER_ESC");
          },
        ],
        { width: 100 },
      );

      await session!.sendText("Start a repeating reply.");
      await session!.waitForText(/The model repeated itself · in \d+s \(try 4\)/, TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(3);

      // One Escape stops the timed retry countdown without needing a second press.
      await session!.sendKeys("Escape");
      await session!.waitForPane(
        (pane) =>
          pane.includes("Cancelled") &&
          !pane.includes("The model repeated itself · in"),
        TIMEOUT,
      );
      await session!.waitForStableComposer(TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(3);
      const paneAfterEsc = await session!.capturePane();
      expect(paneAfterEsc).not.toContain("SHOULD_NOT_SEND_AFTER_ESC");
      expect(paneAfterEsc).not.toContain("TUI_REP_ESC_3_");

      await session!.sendText("Follow up after cancel.");
      const paneAfterFollowUp = await session!.waitForReplyAndTurnEnd("FOLLOW_UP_AFTER_ESC_OK", TIMEOUT);
      expect(paneAfterFollowUp).not.toContain("SHOULD_NOT_SEND_AFTER_ESC");
      expect(queuedGateway.requests).toHaveLength(4);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "pressing Escape twice quickly during a retry wait stops the turn and keeps the composer draft",
    async () => {
      const draft = "KEEP_MY_RETRY_DRAFT";
      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-retry-double-esc-draft-",
        [
          () => retryAfterUnavailable(15),
          fakeGatewayFinalText("SHOULD_NOT_SEND_AFTER_DOUBLE_ESC"),
        ],
        { width: 100 },
      );

      await session!.sendText("Trigger a retry wait.");
      await session!.waitForText(/Gateway error · in \d+s \(try 2\)/, TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(1);

      await session!.sendLiteralText(draft);
      await session!.waitForPane(
        (pane) => lastComposerLine(pane)?.includes(draft) ?? false,
        TIMEOUT,
      );

      // Press Escape twice quickly: the first cancels the retry wait, and the
      // second must not clear the unsent draft.
      session!.sendKeysImmediate(["Escape", "Escape"]);
      let settledSince: number | null = null;
      const paneAfter = await session!.waitForPane((pane) => {
        const ok =
          pane.includes("Cancelled") &&
          !pane.includes("Cancelling") &&
          !pane.includes("Gateway error · in") &&
          (lastComposerLine(pane)?.includes(draft) ?? false);
        if (!ok) {
          settledSince = null;
          return false;
        }
        settledSince ??= Date.now();
        return Date.now() - settledSince >= 300;
      }, TIMEOUT);
      expect(lastComposerLine(paneAfter)).toContain(draft);
      expect(paneAfter).not.toContain("SHOULD_NOT_SEND_AFTER_DOUBLE_ESC");
      expect(queuedGateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "requested file with 20 KB of zeros finishes in the terminal on the third try",
    async () => {
      const encoder = new TextEncoder();
      const content = "0".repeat(20 * 1024);
      const args = { path: "zeros-20k.txt", content };
      const serialized = JSON.stringify(args);
      const chunkSize = 512;
      const makeWriteResponse = (attempt: number): Response => {
        let offset = 0;
        let cancelled = false;
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(
              encoder.encode(`data: ${JSON.stringify({ type: "tool-input-start", id: `w_tui_z_${attempt}`, toolName: "write_file" })}\n\n`),
            );
          },
          pull(controller) {
            if (cancelled) return;
            if (offset < serialized.length) {
              const slice = serialized.slice(offset, offset + chunkSize);
              offset += chunkSize;
              controller.enqueue(
                encoder.encode(`data: ${JSON.stringify({ type: "tool-input-delta", id: `w_tui_z_${attempt}`, delta: slice })}\n\n`),
              );
              return;
            }
            controller.enqueue(
              encoder.encode(`data: ${JSON.stringify({ type: "tool-input-end", id: `w_tui_z_${attempt}` })}\n\n`),
            );
            controller.enqueue(
              encoder.encode(`data: ${JSON.stringify({ type: "tool-call", toolCallId: `w_tui_z_${attempt}`, toolName: "write_file", input: args })}\n\n`),
            );
            controller.enqueue(
              encoder.encode(`data: ${JSON.stringify({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } })}\n\n`),
            );
            try {
              controller.close();
            } catch {}
          },
          cancel() {
            cancelled = true;
          },
        });
        return new Response(stream, {
          status: 200,
          headers: { "content-type": "text/event-stream; charset=utf-8" },
        });
      };

      const { queuedGateway, stderrPath, tracePath } = await launchRouteRecoveryTui(
        "fx-tui-zeros-20k-",
        [
          () => makeWriteResponse(1),
          () => makeWriteResponse(2),
          () => makeWriteResponse(3),
          () => fakeGatewayFinalText("TUI_ZEROS_20K_WRITTEN"),
        ],
        { width: 100, cmd: `${shellQuote(FX_BIN)} --yolo`, traceScopes: "gateway,stream" },
      );

      await session!.sendText("Create zeros-20k.txt with 20 KB of zeros.");
      await session!.waitForReplyAndTurnEnd("TUI_ZEROS_20K_WRITTEN", TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(4);
      const targetPath = join(root!, "workspace", "zeros-20k.txt");
      expect(existsSync(targetPath)).toBe(true);
      expect(readFileSync(targetPath, "utf8")).toBe(content);
      const limits = [...readFileSync(tracePath, "utf8").matchAll(/event=repetition_cut [^\n]*limit_bytes=(\d+)/g)].map(
        (m) => Number(m[1]),
      );
      expect(limits).toEqual([8192, 8192]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "identical endless repeating replies cut every third try at 64 KiB and Escape stops the wait",
    async () => {
      const encoder = new TextEncoder();
      const makeEndlessZeros = (attempt: number): Response => {
        const frame = encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: `t_endless_${attempt}`, delta: "0".repeat(256) })}\n\n`);
        let sent = 0;
        let cancelled = false;
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-start", id: `t_endless_${attempt}` })}\n\n`));
          },
          pull(controller) {
            if (cancelled || sent >= 2_000) {
              try {
                controller.close();
              } catch {}
              return;
            }
            sent += 1;
            controller.enqueue(frame);
          },
          cancel() {
            cancelled = true;
          },
        });
        return new Response(stream, {
          status: 200,
          headers: { "content-type": "text/event-stream; charset=utf-8" },
        });
      };

      const { queuedGateway, stderrPath, tracePath } = await launchRouteRecoveryTui(
        "fx-tui-endless-64k-cadence-",
        [
          () => makeEndlessZeros(1),
          () => makeEndlessZeros(2),
          () => makeEndlessZeros(3),
          () => makeEndlessZeros(4),
          () => makeEndlessZeros(5),
          () => makeEndlessZeros(6),
          () => fakeGatewayFinalText("SHOULD_NOT_SEND_7"),
        ],
        { width: 100, traceScopes: "gateway,stream" },
      );

      await session!.sendText("Keep printing zeros.");
      // After 6 identical cuts (backoff ~1+2+4+8+16 = 31s), wait for try 7 (30s slot) and cancel with one Esc.
      await session!.waitForText(/The model repeated itself · in \d+s \(try 7\)/, TIMEOUT * 3);
      expect(queuedGateway.requests).toHaveLength(6);

      await session!.sendKeys("Escape");
      await session!.waitForPane(
        (pane) => pane.includes("Cancelled") && !pane.includes("The model repeated itself · in"),
        TIMEOUT,
      );
      await session!.waitForStableComposer(TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(6);
      const limits = [...readFileSync(tracePath, "utf8").matchAll(/event=repetition_cut [^\n]*limit_bytes=(\d+)/g)].map(
        (m) => Number(m[1]),
      );
      expect(limits).toEqual([8192, 8192, 65536, 8192, 8192, 65536]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 4,
  );

  test(
    "Escape during repetition retry wait drops discarded provider search from live and resumed history",
    async () => {
      const encoder = new TextEncoder();
      const makeRepeating = (attempt: number, withExa: boolean): Response => {
        const unit = `TUI_REP_EXA_${attempt}_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH`;
        const frame = encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: `t_ex_${attempt}`, delta: unit.repeat(2) })}\n\n`);
        let sent = 0;
        let cancelled = false;
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-start", id: `t_ex_${attempt}` })}\n\n`));
            if (withExa) {
              controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: `t_ex_${attempt}`, delta: "PREFIX_DISCARDED_ESC_P1 " })}\n\n`));
              controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "tool-input-start", id: "exa_discard_esc_1", toolName: "exa_search", providerExecuted: true })}\n\n`));
              controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "tool-call", toolCallId: "exa_discard_esc_1", toolName: "exa_search", input: { query: "discarded esc query" }, providerExecuted: true })}\n\n`));
              controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "tool-result", toolCallId: "exa_discard_esc_1", toolName: "exa_search", result: { content: "RESULT_DISCARDED_ESC_E1" }, providerExecuted: true })}\n\n`));
            }
          },
          pull(controller) {
            if (cancelled || sent >= 8_000) {
              try {
                controller.close();
              } catch {}
              return;
            }
            sent += 1;
            controller.enqueue(frame);
          },
          cancel() {
            cancelled = true;
          },
        });
        return new Response(stream, {
          status: 200,
          headers: { "content-type": "text/event-stream; charset=utf-8" },
        });
      };

      const { queuedGateway, stderrPath } = await launchRouteRecoveryTui(
        "fx-tui-rep-exa-esc-",
        [
          () => makeRepeating(1, true),
          () => makeRepeating(2, false),
          () => makeRepeating(3, false),
          (body) => {
            if (body.includes("Live follow up after Esc.")) return fakeGatewayFinalText("LIVE_FOLLOW_UP_CLEAN");
            return fakeGatewayFinalText("UNEXPECTED_LIVE_REQUEST");
          },
          (body) => {
            if (body.includes("Resumed follow up after Esc.")) return fakeGatewayFinalText("RESUMED_FOLLOW_UP_CLEAN");
            return fakeGatewayFinalText("UNEXPECTED_RESUMED_REQUEST");
          },
        ],
        { width: 100 },
      );

      const home = join(root!, "home");
      const workspace = realpathSync(join(root!, "workspace"));
      await session!.sendText("Search and repeat.");
      await session!.waitForText(/The model repeated itself · in \d+s \(try 4\)/, TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(3);

      await session!.sendKeys("Escape");
      await session!.waitForPane(
        (pane) => pane.includes("Cancelled") && !pane.includes("The model repeated itself · in"),
        TIMEOUT,
      );
      await session!.waitForStableComposer(TIMEOUT);

      await session!.sendText("Live follow up after Esc.");
      await session!.waitForReplyAndTurnEnd("LIVE_FOLLOW_UP_CLEAN", TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(4);
      const liveBody = queuedGateway.requests[3]!.body;
      expect(liveBody).not.toContain("PREFIX_DISCARDED_ESC_P1");
      expect(liveBody).not.toContain("RESULT_DISCARDED_ESC_E1");
      expect(liveBody).not.toContain("exa_discard_esc_1");

      await session!.kill();
      const resumedStderr = join(root!, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        width: 100,
        height: 24,
        minimumHistoryLines: 200,
        stderrPath: resumedStderr,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-route-recovery-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
          FX_GATEWAY_BASE_URL: queuedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: queuedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${queuedGateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: MODEL,
        },
      });
      await session.waitForComposer(TIMEOUT);
      const resumedPane = await session.capturePane();
      expect(resumedPane).not.toContain("PREFIX_DISCARDED_ESC_P1");
      expect(resumedPane).not.toContain("RESULT_DISCARDED_ESC_E1");

      await session.sendText("Resumed follow up after Esc.");
      await session.waitForReplyAndTurnEnd("RESUMED_FOLLOW_UP_CLEAN", TIMEOUT);
      expect(queuedGateway.requests).toHaveLength(5);
      const resumedBody = queuedGateway.requests[4]!.body;
      expect(resumedBody).not.toContain("PREFIX_DISCARDED_ESC_P1");
      expect(resumedBody).not.toContain("RESULT_DISCARDED_ESC_E1");
      expect(resumedBody).not.toContain("exa_discard_esc_1");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );
});

// Completed provider-executed searches must match between the next live turn
// and --resume (tests/tla/session/HistoryReadBack.tla LiveIsReload).
describe("interrupted provider search history parity", () => {
  const FIRST_CALL_ID = "search_first";
  const SECOND_CALL_ID = "search_second";
  const FIRST_QUERY = "alpha parity query";
  const SECOND_QUERY = "beta parity query";
  const FIRST_MARKER = "PARITY_FIRST_RESULT_MARKER";
  const PARTIAL_TEXT = "PARITY_PARTIAL_TRAILING_TEXT";
  const INITIAL_PROMPT = "Run the provider search checks.";
  const STEER_PROMPT = "STEER_FOLLOW_UP_CHECK";
  const LIVE_PROMPT = "LIVE_FOLLOW_UP_CHECK";
  const RESUME_PROMPT = "RESUME_FOLLOW_UP_CHECK";

  type ProviderSearchToolName = "exa_search" | "perplexity_search" | "parallel_search";
  type PromptToolEntry = { messageIndex: number; role: string; part: Record<string, unknown> };
  type HeldStage = { events: Record<string, unknown>[]; readyTexts: string[]; readyLogNeedles?: string[] };
  type ParityCase =
    | { interrupt: "none"; events: Record<string, unknown>[]; normalReply: string }
    | {
        interrupt: "ctrl-c" | "double-esc" | "steer";
        stages: HeldStage[];
        nextChunkSize?: () => number;
        preludeResponses?: Array<() => Response>;
      };

  type HeldParityStream = {
    readonly response: Response;
    readonly started: boolean;
    readonly cancelled: boolean;
    sendEvents(events: Record<string, unknown>[], nextChunkSize?: () => number): void;
    close(): void;
  };

  function openHeldParityStream(): HeldParityStream {
    const encoder = new TextEncoder();
    let controller: ReadableStreamDefaultController<Uint8Array> | null = null;
    let timer: ReturnType<typeof setInterval> | undefined;
    let started = false;
    let closed = false;
    let cancelled = false;
    const queued: Uint8Array[] = [];

    const close = () => {
      if (closed) return;
      closed = true;
      if (timer) {
        clearInterval(timer);
        timer = undefined;
      }
      try {
        controller?.close();
      } catch {
        // Stream already closed or cancelled by the client.
      }
    };

    const writeBytes = (chunk: Uint8Array) => {
      if (closed) return;
      if (!controller) {
        queued.push(chunk);
        return;
      }
      try {
        controller.enqueue(chunk);
      } catch {
        cancelled = true;
        close();
      }
    };

    const write = (chunk: string) => writeBytes(encoder.encode(chunk));

    const response = new Response(
      new ReadableStream<Uint8Array>({
        start(ctrl) {
          controller = ctrl;
          started = true;
          for (const chunk of queued.splice(0)) writeBytes(chunk);
          write(": hold-active-turn\n\n");
          timer = setInterval(() => write(": hold-active-turn\n\n"), 50);
        },
        cancel() {
          cancelled = true;
          close();
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );

    return {
      response,
      get started() {
        return started;
      },
      get cancelled() {
        return cancelled;
      },
      sendEvents(events, nextChunkSize) {
        const payload = events.map((event) => sseData(event)).join("");
        if (!nextChunkSize) {
          write(payload);
          return;
        }
        const bytes = encoder.encode(payload);
        for (let offset = 0; offset < bytes.length; ) {
          const size = Math.max(1, nextChunkSize());
          writeBytes(bytes.subarray(offset, offset + size));
          offset += size;
        }
      },
      close,
    };
  }

  function providerSearchStart(
    id: string,
    query: string,
    toolName: ProviderSearchToolName = "exa_search",
  ): Record<string, unknown>[] {
    const input = { query };
    return [
      { type: "tool-input-start", id, toolName, providerExecuted: true },
      { type: "tool-input-delta", id, delta: JSON.stringify(input) },
      { type: "tool-input-end", id },
      { type: "tool-call", toolCallId: id, toolName, input, providerExecuted: true },
    ];
  }

  function providerSearchResult(
    id: string,
    marker: string,
    toolName: ProviderSearchToolName = "exa_search",
  ): Record<string, unknown> {
    return {
      type: "tool-result",
      toolCallId: id,
      toolName,
      providerExecuted: true,
      result: {
        results: [{ title: "Example result", url: "https://example.com/result", highlights: [marker] }],
      },
    };
  }

  function toolEntriesForCall(prompt: unknown, callId: string): PromptToolEntry[] {
    if (!Array.isArray(prompt)) return [];
    const entries: PromptToolEntry[] = [];
    for (const [messageIndex, message] of (prompt as Array<{ role?: unknown; content?: unknown }>).entries()) {
      if (typeof message?.role !== "string" || !Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part && typeof part === "object" && (part.toolCallId === callId || part.id === callId)) {
          entries.push({ messageIndex, role: message.role, part });
        }
      }
    }
    return entries;
  }

  function userMessageIndex(prompt: unknown, needle: string): number {
    if (!Array.isArray(prompt)) return -1;
    return (prompt as Array<{ role?: unknown; content?: unknown }>).findIndex(
      (message) => message?.role === "user" && contentText(message.content).includes(needle),
    );
  }

  function singleRootSessionId(targetHome: string): string | null {
    if (!existsSync(storeRoot(targetHome))) return null;
    const ids = rootSessionIds(targetHome);
    return ids.length === 1 ? ids[0]! : null;
  }

  function hasTurnLogKind(targetHome: string, id: string, kind: string): boolean {
    const path = join(sessionDir(targetHome, id), "log.jsonl");
    if (!existsSync(path)) return false;
    return logLines(targetHome, id).some((line) => line.kind === kind && Number((line as { turn?: unknown }).turn) === 1);
  }

  async function runParityCase(spec: ParityCase): Promise<{ steerPrompt: unknown; livePrompt: unknown; resumePrompt: unknown }> {
    let home: string | null = null;
    let resumeHome: string | null = null;
    let caseRoot: string | null = null;
    let host: ReturnType<typeof startDynamicFakeGateway> | null = null;
    let heldStream: HeldParityStream | null = null;
    const routeErrors: string[] = [];
    let requestCount = 0;
    let steerPrompt: unknown = null;
    let livePrompt: unknown = null;
    let resumePrompt: unknown = null;

    try {
      home = createIsolatedTestHome();
      resumeHome = createIsolatedTestHome();
      const fxHome = join(home, ".fx");
      const resumeFxHome = join(resumeHome, ".fx");
      caseRoot = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-search-parity-")));
      root = caseRoot;
      const workspace = join(caseRoot, "workspace");
      const stderrPath = join(caseRoot, "stderr.log");
      mkdirSync(fxHome, { recursive: true });
      mkdirSync(resumeFxHome, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(fxHome, "settings.json"), "{}");

      const prelude = spec.interrupt === "none" ? [] : (spec.preludeResponses ?? []);
      let preludeIndex = 0;

      host = startDynamicFakeGateway(
        (raw) => {
          try {
            requestCount += 1;
            const parsed = JSON.parse(raw) as { prompt?: Array<{ role?: string; content?: unknown }> };
            const latest = contentText(parsed.prompt?.findLast((m) => m.role === "user")?.content);
            if (preludeIndex < prelude.length) {
              return prelude[preludeIndex++]!();
            }
            if (latest.includes(INITIAL_PROMPT) || (prelude.length > 0 && heldStream === null)) {
              if (spec.interrupt === "none") return fakeGatewaySse(spec.events);
              heldStream?.close();
              heldStream = openHeldParityStream();
              return heldStream.response;
            }
            if (spec.interrupt === "steer" && latest.includes(STEER_PROMPT)) {
              steerPrompt = parsed.prompt ?? [];
              return fakeGatewayFinalText("STEER_PARITY_OK");
            }
            if (latest.includes(LIVE_PROMPT)) {
              livePrompt = parsed.prompt ?? [];
              return fakeGatewayFinalText("LIVE_PARITY_OK");
            }
            if (latest.includes(RESUME_PROMPT)) {
              resumePrompt = parsed.prompt ?? [];
              return fakeGatewayFinalText("RESUME_PARITY_OK");
            }
            throw new Error(`unexpected gateway prompt: ${latest}`);
          } catch (error) {
            routeErrors.push(String(error));
            return new Response("fixture route error", { status: 422 });
          }
        },
        { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierDecision: "clear" },
      );
      gateway = host;

      const envFor = (targetHome: string, targetFxHome: string) => ({
        HOME: targetHome,
        FX_HOME: targetFxHome,
        AI_GATEWAY_API_KEY: "fake-provider-search-parity",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_MODEL: MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: host!.baseUrl,
        FX_GATEWAY_CHAT_URL: host!.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: host!.chatUrl,
        FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
        FX_TEST_GATEWAY_MODELS_URL: `${host!.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
        NO_COLOR: "1",
      });

      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --model ${shellQuote(MODEL)}`,
        cwd: workspace,
        width: 140,
        height: 36,
        isolated: true,
        remainOnExit: true,
        stderrPath,
        env: envFor(home, fxHome),
      });

      await session.waitForStableComposer(TIMEOUT);
      await session.sendText(INITIAL_PROMPT);

      if (spec.interrupt === "none") {
        await session.waitForReplyAndTurnEnd(spec.normalReply, TIMEOUT);
        await waitForCondition(() => committedRootTurns(home!) === 1, "completed turn committed", TIMEOUT);
      } else {
        await waitForCondition(() => heldStream?.started === true, "initial provider search stream started", TIMEOUT);
        for (const stage of spec.stages) {
          heldStream!.sendEvents(stage.events, spec.nextChunkSize);
          await session.waitForPane(
            (pane) => stage.readyTexts.every((text) => pane.includes(text)),
            TIMEOUT,
          );
          if (stage.readyLogNeedles && stage.readyLogNeedles.length > 0) {
            await waitForCondition(() => {
              const id = singleRootSessionId(home!);
              if (!id) return false;
              const path = join(sessionDir(home!, id), "log.jsonl");
              if (!existsSync(path)) return false;
              const rawLog = readFileSync(path, "utf8");
              return stage.readyLogNeedles!.every((needle) => rawLog.includes(needle));
            }, `session log recorded ${stage.readyLogNeedles.join(",")}`, TIMEOUT);
          }
        }
        if (spec.interrupt === "ctrl-c") {
          await session.sendKeys("C-c");
        } else if (spec.interrupt === "double-esc") {
          await session.sendInterruptEscapePair(TIMEOUT);
        } else {
          await session.sendText(STEER_PROMPT);
        }
        await waitForCondition(() => heldStream?.cancelled === true, "interrupted stream aborted", TIMEOUT);
        if (spec.interrupt === "steer") {
          await session.waitForReplyAndTurnEnd("STEER_PARITY_OK", TIMEOUT);
          await waitForCondition(() => steerPrompt !== null, "steered request captured", TIMEOUT);
          await waitForCondition(() => committedRootTurns(home!) === 1, "steered turn committed", TIMEOUT);
        } else {
          await session.waitForPane(
            (pane) => (pane.includes("Cancelled") || pane.includes("What can fx do differently?")) && hasEmptyComposer(pane),
            TIMEOUT,
          );
          await waitForCondition(() => {
            const id = singleRootSessionId(home!);
            return id !== null && hasTurnLogKind(home!, id, "turn_interrupted");
          }, "interrupted turn persisted", TIMEOUT);
        }
      }

      // Snapshot the saved session directory right after turn 1 settles so --resume
      // reads the exact same pre-follow-up point as the next live turn.
      const sessionId = singleRootSessionId(home);
      expect(sessionId).not.toBeNull();
      mkdirSync(storeRoot(resumeHome), { recursive: true });
      cpSync(sessionDir(home, sessionId!), sessionDir(resumeHome, sessionId!), { recursive: true });
      copyFileSync(join(fxHome, "settings.json"), join(resumeFxHome, "settings.json"));

      await session.waitForStableComposer(TIMEOUT);
      await session.sendText(LIVE_PROMPT);
      await session.waitForReplyAndTurnEnd("LIVE_PARITY_OK", TIMEOUT);
      await waitForCondition(() => livePrompt !== null, "live follow-up request captured", TIMEOUT);

      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("/quit");
      await waitForCondition(() => session!.paneStatus().dead, "tui exit", TIMEOUT);
      expect(session.paneStatus().status).toBe(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.kill();
      session = null;

      const resumed = await runFx(["ask", "--resume", sessionId!, RESUME_PROMPT], {
        cwd: workspace,
        env: envFor(resumeHome, resumeFxHome),
        timeoutMs: TIMEOUT,
      });
      expect(resumed.stderr).toBe("");
      expect(resumed.code).toBe(0);
      expect(resumed.stdout).toContain("RESUME_PARITY_OK");
      await waitForCondition(() => resumePrompt !== null, "resumed follow-up request captured", TIMEOUT);
      expect(routeErrors).toEqual([]);
      expect(requestCount).toBe((spec.interrupt === "steer" ? 4 : 3) + prelude.length);
      expect(userMessageIndex(livePrompt, INITIAL_PROMPT)).toBeGreaterThanOrEqual(0);
      expect(userMessageIndex(resumePrompt, INITIAL_PROMPT)).toBeGreaterThanOrEqual(0);
      return { steerPrompt, livePrompt, resumePrompt };
    } finally {
      heldStream?.close();
      if (session) {
        await session.kill();
        session = null;
      }
      if (host) host.stop();
      gateway = null;
      if (home) cleanupIsolatedTestHome(home);
      if (resumeHome) cleanupIsolatedTestHome(resumeHome);
      if (caseRoot) {
        rmSync(caseRoot, { recursive: true, force: true });
        if (root === caseRoot) root = null;
      }
    }
  }

  function expectOrderedSearchPair(
    prompt: unknown,
    entries: PromptToolEntry[],
    followUpNeedle: string,
  ): void {
    expect(entries.map((entry) => entry.role)).toEqual(["assistant", "tool"]);
    expect(entries.map((entry) => entry.part.type)).toEqual(["tool-call", "tool-result"]);
    expect(JSON.stringify(entries)).toContain(FIRST_MARKER);
    const initialIndex = userMessageIndex(prompt, INITIAL_PROMPT);
    const followUpIndex = userMessageIndex(prompt, followUpNeedle);
    expect(initialIndex).toBeGreaterThanOrEqual(0);
    expect(entries[0]!.messageIndex).toBeGreaterThan(initialIndex);
    expect(entries[1]!.messageIndex).toBe(entries[0]!.messageIndex + 1);
    expect(entries[1]!.messageIndex).toBeLessThan(followUpIndex);
  }

  function expectCompletedSearchParity(livePrompt: unknown, resumePrompt: unknown): void {
    const liveFirst = toolEntriesForCall(livePrompt, FIRST_CALL_ID);
    const resumeFirst = toolEntriesForCall(resumePrompt, FIRST_CALL_ID);
    expect(liveFirst).toHaveLength(2);
    const payload = (entries: PromptToolEntry[]) => entries.map(({ role, part }) => ({ role, part }));
    expect(payload(liveFirst)).toEqual(payload(resumeFirst));

    expect(JSON.stringify(livePrompt)).toContain(FIRST_MARKER);
    expect(JSON.stringify(resumePrompt)).toContain(FIRST_MARKER);
    expectOrderedSearchPair(livePrompt, liveFirst, LIVE_PROMPT);
    expectOrderedSearchPair(resumePrompt, resumeFirst, RESUME_PROMPT);
  }

  function expectCallAbsent(prompt: unknown, callId: string, query: string): void {
    expect(toolEntriesForCall(prompt, callId)).toEqual([]);
    const serialized = JSON.stringify(prompt);
    expect(serialized).not.toContain(JSON.stringify(callId));
    expect(serialized).not.toContain(query);
  }

  test.skipIf(!tmuxAvailable())(
    "completed provider search followed by normal finish appears identically live and on resume",
    async () => {
      const { livePrompt, resumePrompt } = await runParityCase({
        interrupt: "none",
        normalReply: "NORMAL_SEARCH_DONE",
        events: [
          ...providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
          providerSearchResult(FIRST_CALL_ID, FIRST_MARKER),
          { type: "text-delta", id: "answer", delta: "NORMAL_SEARCH_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ],
      });
      const liveFirst = toolEntriesForCall(livePrompt, FIRST_CALL_ID);
      expect(liveFirst).toHaveLength(2);
      expectCompletedSearchParity(livePrompt, resumePrompt);
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "uncompleted provider search interrupted by Ctrl+C is absent live and on resume",
    async () => {
      const { livePrompt, resumePrompt } = await runParityCase({
        interrupt: "ctrl-c",
        stages: [
          {
            events: providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
            readyTexts: ["Searching", FIRST_QUERY],
          },
        ],
      });
      expectCallAbsent(livePrompt, FIRST_CALL_ID, FIRST_QUERY);
      expectCallAbsent(resumePrompt, FIRST_CALL_ID, FIRST_QUERY);
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "Ctrl+C during a second provider search keeps completed search history identical live and on resume",
    async () => {
      const { livePrompt, resumePrompt } = await runParityCase({
        interrupt: "ctrl-c",
        stages: [
          {
            events: [
              ...providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
              providerSearchResult(FIRST_CALL_ID, FIRST_MARKER),
            ],
            readyTexts: ["Searched"],
          },
          {
            events: providerSearchStart(SECOND_CALL_ID, SECOND_QUERY),
            readyTexts: ["Searching the web", FIRST_QUERY, SECOND_QUERY],
          },
        ],
      });
      expectCallAbsent(livePrompt, SECOND_CALL_ID, SECOND_QUERY);
      expectCallAbsent(resumePrompt, SECOND_CALL_ID, SECOND_QUERY);
      expectCompletedSearchParity(livePrompt, resumePrompt);
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "double-Escape during a second provider search keeps completed search history identical live and on resume",
    async () => {
      const { livePrompt, resumePrompt } = await runParityCase({
        interrupt: "double-esc",
        stages: [
          {
            events: [
              ...providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
              providerSearchResult(FIRST_CALL_ID, FIRST_MARKER),
            ],
            readyTexts: ["Searched"],
          },
          {
            events: providerSearchStart(SECOND_CALL_ID, SECOND_QUERY),
            readyTexts: ["Searching the web", FIRST_QUERY, SECOND_QUERY],
          },
        ],
      });
      expectCallAbsent(livePrompt, SECOND_CALL_ID, SECOND_QUERY);
      expectCallAbsent(resumePrompt, SECOND_CALL_ID, SECOND_QUERY);
      expectCompletedSearchParity(livePrompt, resumePrompt);
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "Ctrl+C during trailing text after a completed provider search keeps completed search history identical live and on resume",
    async () => {
      const { livePrompt, resumePrompt } = await runParityCase({
        interrupt: "ctrl-c",
        stages: [
          {
            events: [
              ...providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
              providerSearchResult(FIRST_CALL_ID, FIRST_MARKER),
            ],
            readyTexts: ["Searched"],
          },
          {
            events: [{ type: "text-delta", id: "partial", delta: PARTIAL_TEXT }],
            readyTexts: ["Searched", PARTIAL_TEXT],
          },
        ],
      });
      expectCompletedSearchParity(livePrompt, resumePrompt);
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "steering during a second provider search after a completed search keeps completed search history identical live and on resume",
    async () => {
      const { steerPrompt, livePrompt, resumePrompt } = await runParityCase({
        interrupt: "steer",
        stages: [
          {
            events: [
              ...providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
              providerSearchResult(FIRST_CALL_ID, FIRST_MARKER),
            ],
            readyTexts: ["Searched"],
          },
          {
            events: providerSearchStart(SECOND_CALL_ID, SECOND_QUERY),
            readyTexts: ["Searching the web", FIRST_QUERY, SECOND_QUERY],
          },
        ],
      });
      expectCallAbsent(steerPrompt, SECOND_CALL_ID, SECOND_QUERY);
      const steerFirst = toolEntriesForCall(steerPrompt, FIRST_CALL_ID);
      expect(steerFirst).toHaveLength(2);
      expectOrderedSearchPair(steerPrompt, steerFirst, STEER_PROMPT);
      expectCallAbsent(livePrompt, SECOND_CALL_ID, SECOND_QUERY);
      expectCallAbsent(resumePrompt, SECOND_CALL_ID, SECOND_QUERY);
      expectCompletedSearchParity(livePrompt, resumePrompt);
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "seeded randomized interrupted provider searches match live and on resume across chunk sizes and interrupt modes",
    async () => {
      let state = 0x5eed7530;
      const nextU32 = (): number => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const nextInt = (max: number): number => nextU32() % max;
      const tools: readonly ProviderSearchToolName[] = ["exa_search", "perplexity_search", "parallel_search"];
      const interrupts = ["ctrl-c", "double-esc", "steer"] as const;
      const allToolEntries = (prompt: unknown): PromptToolEntry[] => {
        if (!Array.isArray(prompt)) return [];
        const entries: PromptToolEntry[] = [];
        for (const [messageIndex, message] of (prompt as Array<{ role?: unknown; content?: unknown }>).entries()) {
          if (typeof message?.role !== "string" || !Array.isArray(message.content)) continue;
          for (const part of message.content as Array<Record<string, unknown>>) {
            if (part && typeof part === "object" && (part.type === "tool-call" || part.type === "tool-result")) {
              entries.push({ messageIndex, role: message.role, part });
            }
          }
        }
        return entries;
      };
      const payload = (entries: PromptToolEntry[]) => entries.map(({ role, part }) => ({ role, part }));

      for (let c = 0; c < 9; c++) {
        const completedCount = 1 + nextInt(3);
        const interrupt = interrupts[nextInt(interrupts.length)]!;
        const tailKind = nextInt(3);
        const stages: HeldStage[] = [];
        const completed: Array<{ id: string; query: string; marker: string; toolName: ProviderSearchToolName }> = [];
        for (let k = 0; k < completedCount; k++) {
          const toolName = tools[nextInt(tools.length)]!;
          const id = `fz_${c}_${k}`;
          const query = `fzq ${c} ${k}`;
          const marker = `FZM_${c}_${k}`;
          const events: Record<string, unknown>[] = [];
          const readyTexts = ["Searched"];
          if (nextInt(2) === 1) {
            const prose = `FZPROSE_${c}_${k} `;
            events.push({ type: "text-delta", id: `p_${c}_${k}`, delta: prose });
            readyTexts.push(prose.trim());
          }
          events.push(...providerSearchStart(id, query, toolName));
          events.push(providerSearchResult(id, marker, toolName));
          stages.push({ events, readyTexts, readyLogNeedles: [id] });
          completed.push({ id, query, marker, toolName });
        }
        let held: { id: string; query: string; toolName: ProviderSearchToolName } | null = null;
        if (tailKind === 0) {
          const trail = `FZTRAIL_${c}`;
          stages.push({
            events: [{ type: "text-delta", id: `t_${c}`, delta: trail }],
            readyTexts: [trail],
          });
        } else if (tailKind === 1) {
          held = { id: `fz_${c}_held`, query: `fzq ${c} held`, toolName: tools[nextInt(tools.length)]! };
          stages.push({
            events: providerSearchStart(held.id, held.query, held.toolName),
            readyTexts: ["Searching"],
          });
        }

        const label = `seed=0x5eed7530 case=${c} interrupt=${interrupt} tail=${tailKind} completed=${completed.map((x) => `${x.id}:${x.toolName}`).join(",")}`;
        try {
          const { steerPrompt, livePrompt, resumePrompt } = await runParityCase({
            interrupt,
            stages,
            nextChunkSize: () => 1 + nextInt(48),
          });
          const liveTools = allToolEntries(livePrompt);
          const resumeTools = allToolEntries(resumePrompt);
          expect(payload(liveTools)).toEqual(payload(resumeTools));
          if (interrupt === "steer") {
            expect(payload(allToolEntries(steerPrompt))).toEqual(payload(liveTools));
          }
          const checkPrompt = (prompt: unknown, followUp: string) => {
            const entries = allToolEntries(prompt);
            expect(entries).toHaveLength(completed.length * 2);
            const initialIndex = userMessageIndex(prompt, INITIAL_PROMPT);
            const followUpIndex = userMessageIndex(prompt, followUp);
            expect(initialIndex).toBeGreaterThanOrEqual(0);
            expect(followUpIndex).toBeGreaterThan(initialIndex);
            const callIds = entries.filter((e) => e.part.type === "tool-call").map((e) => e.part.toolCallId ?? e.part.id);
            const resultIds = entries.filter((e) => e.part.type === "tool-result").map((e) => e.part.toolCallId ?? e.part.id);
            expect(callIds).toEqual(completed.map((x) => x.id));
            expect(resultIds).toEqual(completed.map((x) => x.id));
            for (const item of completed) {
              const pair = toolEntriesForCall(prompt, item.id);
              expect(pair.map((e) => e.role)).toEqual(["assistant", "tool"]);
              expect(pair.map((e) => e.part.type)).toEqual(["tool-call", "tool-result"]);
              expect(JSON.stringify(pair)).toContain(item.marker);
              expect(pair[0]!.messageIndex).toBeGreaterThan(initialIndex);
              expect(pair[1]!.messageIndex).toBeGreaterThan(pair[0]!.messageIndex);
              expect(pair[1]!.messageIndex).toBeLessThan(followUpIndex);
            }
            if (held) expectCallAbsent(prompt, held.id, held.query);
          };
          checkPrompt(livePrompt, LIVE_PROMPT);
          checkPrompt(resumePrompt, RESUME_PROMPT);
          if (interrupt === "steer") checkPrompt(steerPrompt, STEER_PROMPT);
        } catch (error) {
          throw new Error(`${label}: ${error instanceof Error ? error.message : String(error)}`);
        }
      }
    },
    TIMEOUT * 5,
  );

  test.skipIf(!tmuxAvailable())(
    "repetition-discarded provider search is not resurrected when retried attempt reuses its call id and is steered",
    async () => {
      const encoder = new TextEncoder();
      const makeRepeatingAttempt = (): Response => {
        const unit = "REP_PARITY_UNIT_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKL";
        const frame = encoder.encode(sseData({ type: "text-delta", id: "rep_t1", delta: unit.repeat(2) }));
        let sent = 0;
        let cancelled = false;
        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(encoder.encode(sseData({ type: "text-start", id: "rep_t1" })));
              controller.enqueue(encoder.encode(sseData({ type: "text-delta", id: "rep_t1", delta: "PREFIX_DISCARDED_A1 " })));
              for (const event of [
                ...providerSearchStart(FIRST_CALL_ID, "discarded query a1"),
                providerSearchResult(FIRST_CALL_ID, "RESULT_DISCARDED_A1"),
              ]) {
                controller.enqueue(encoder.encode(sseData(event)));
              }
            },
            pull(controller) {
              if (cancelled || sent >= 8_000) {
                try {
                  controller.close();
                } catch {
                  // Stream already closed or cancelled by the client.
                }
                return;
              }
              sent += 1;
              controller.enqueue(frame);
            },
            cancel() {
              cancelled = true;
            },
          }),
          { status: 200, headers: { "content-type": "text/event-stream; charset=utf-8" } },
        );
      };

      const { steerPrompt, livePrompt, resumePrompt } = await runParityCase({
        interrupt: "steer",
        preludeResponses: [makeRepeatingAttempt],
        stages: [
          {
            events: [
              { type: "text-delta", id: "a2_t", delta: "P2 " },
              ...providerSearchStart(FIRST_CALL_ID, FIRST_QUERY),
              providerSearchResult(FIRST_CALL_ID, FIRST_MARKER),
            ],
            readyTexts: ["P2", "Searched"],
            readyLogNeedles: [FIRST_MARKER],
          },
          {
            events: [{ type: "text-delta", id: "a2_tail", delta: PARTIAL_TEXT }],
            readyTexts: [PARTIAL_TEXT],
          },
        ],
      });

      for (const prompt of [steerPrompt, livePrompt, resumePrompt]) {
        const serialized = JSON.stringify(prompt);
        expect(serialized).not.toContain("PREFIX_DISCARDED_A1");
        expect(serialized).not.toContain("RESULT_DISCARDED_A1");
        expect(serialized).not.toContain("discarded query a1");
        expect(serialized).toContain("P2 ");
        expect(serialized).toContain(PARTIAL_TEXT);
      }
      const steerFirst = toolEntriesForCall(steerPrompt, FIRST_CALL_ID);
      expect(steerFirst).toHaveLength(2);
      expectOrderedSearchPair(steerPrompt, steerFirst, STEER_PROMPT);
      expectCompletedSearchParity(livePrompt, resumePrompt);
    },
    TIMEOUT * 3,
  );
});

test.skipIf(!tmuxAvailable())(
  "tui does not emit reasoning summary option for OpenAI",
  async () => {
    const { queuedGateway, stderrPath, tracePath } = await launchRouteRecoveryTui(
      "fx-tui-reasoning-summary-",
      [fakeGatewayFinalText("TUI_NO_OMIT_OK")],
      { traceScopes: "gateway" },
    );

    await session!.sendText("Say hello.");
    await session!.waitForReplyAndTurnEnd("TUI_NO_OMIT_OK", TIMEOUT);

    expect(queuedGateway.requests.length).toBeGreaterThanOrEqual(1);
    const raw = queuedGateway.requests[0]!.body;
    const body = JSON.parse(raw);
    expect(body.providerOptions?.openai).toBeUndefined();
    expect(raw).not.toContain("reasoningSummary");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const traceLines = readFileSync(tracePath, "utf8")
      .split("\n")
      .filter((line) => line.includes("[gateway] event=provider_options"));
    expect(traceLines.length).toBeGreaterThanOrEqual(1);
    expect(traceLines[0]).toContain(`model=${MODEL} `);
  },
  TIMEOUT,
);

describe("held block reset on same-chunk close and reopen", () => {
  type HeldFuzzBlock = {
    kind: "code" | "table";
    lang: string;
    openText: string;
    closeText: string;
    status: string;
    count: number;
    mustContain: string[];
    mustNotContain: string[];
  };

  function heldStatus(kind: "code" | "table", count: number): string {
    return kind === "code"
      ? `Writing code… ${count} line${count === 1 ? "" : "s"}`
      : `Writing table… ${count} row${count === 1 ? "" : "s"}`;
  }

  function makeMulberry32(seed: number): () => number {
    let a = seed >>> 0;
    return () => {
      a = (a + 0x6d2b79f5) >>> 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  async function launchHeldSession(
    prefix: string,
    handler: (body: string) => Response | Promise<Response>,
    remainOnExit = false,
  ) {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
    const home = join(dir, "home");
    const workspace = join(dir, "workspace");
    const stderrPath = join(dir, "stderr.log");
    const tracePath = join(dir, "trace.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const gw = startDynamicFakeGateway(handler);
    const tui = await TmuxSession.create({
      cwd: workspace,
      width: 120,
      height: 40,
      isolated: true,
      remainOnExit,
      minimumHistoryLines: 1000,
      stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-held-block-reset-key",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_MODEL: MODEL,
        FX_PERMISSION_MODE: "auto",
        FX_GATEWAY_BASE_URL: gw.baseUrl,
        FX_GATEWAY_CHAT_URL: gw.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "agent,transcript",
        NO_COLOR: "1",
      },
    });
    const dispose = async () => {
      await tui.kill();
      gw.stop();
      rmSync(dir, { recursive: true, force: true });
    };
    try {
      await tui.waitForStableComposer(TIMEOUT);
      return { tui, tracePath, stderrPath, dispose };
    } catch (error) {
      await dispose();
      throw error;
    }
  }

  function buildCodeBlock(lang: string, lines: string[], mustNotContain: string[]): HeldFuzzBlock {
    return {
      kind: "code",
      lang,
      openText: `\`\`\`${lang}\n${lines.join("\n")}\n`,
      closeText: "```\n",
      status: heldStatus("code", lines.length),
      count: lines.length,
      mustContain: [lang, ...lines],
      mustNotContain,
    };
  }

  function buildTableBlock(
    headers: [string, string],
    rows: Array<[string, string]>,
    mustNotContain: string[],
  ): HeldFuzzBlock {
    const body = [
      `| ${headers[0]} | ${headers[1]} |`,
      `| ${"-".repeat(headers[0].length)} | ${"-".repeat(headers[1].length)} |`,
      ...rows.map(([a, b]) => `| ${a} | ${b} |`),
    ].join("\n");
    const count = rows.length + 2;
    return {
      kind: "table",
      lang: "",
      openText: `${body}\n`,
      closeText: "\n",
      status: heldStatus("table", count),
      count,
      mustContain: [headers[0], headers[1], ...rows.flat()],
      mustNotContain,
    };
  }

  async function waitForCancelledAfter(tui: TmuxSession, marker: string): Promise<void> {
    await tui.waitForPane((pane) => {
      const parts = pane.split(marker);
      return parts.length >= 2 && parts[parts.length - 1]!.includes("Cancelled") && hasEmptyComposer(pane);
    }, TIMEOUT);
  }

  function assertAfterMarker(
    scrollback: string,
    marker: string,
    mustContain: string[],
    mustNotContain: string[],
    context: string,
  ): void {
    const parts = scrollback.split(marker);
    if (parts.length < 2) {
      throw new Error(`${context}: missing marker ${JSON.stringify(marker)}\n${scrollback}`);
    }
    const tail = parts[parts.length - 1]!.split("Cancelled")[0]!;
    for (const needle of mustContain) {
      if (!tail.includes(needle)) {
        throw new Error(`${context}: expected ${JSON.stringify(needle)} after ${marker}\n--- tail ---\n${tail}`);
      }
    }
    for (const forbidden of mustNotContain) {
      if (tail.includes(forbidden)) {
        throw new Error(`${context}: unexpected ${JSON.stringify(forbidden)} after ${marker}\n--- tail ---\n${tail}`);
      }
    }
  }

  test.skipIf(!tmuxAvailable())(
    "same-chunk close and reopen freezes the second code block or table cleanly on cancel and SIGTERM",
    async () => {
      const queue: Array<ReturnType<typeof heldFakeGatewayFinalText>> = [];
      let reqIdx = 0;
      const env = await launchHeldSession("fx-held-reset-e2e-", () => {
        const entry = queue[reqIdx++];
        if (!entry) throw new Error(`unexpected gateway request #${reqIdx}`);
        return entry.response;
      });
      try {
        // 1. Longer rust code block after closing python in one chunk (Esc Esc cancel).
        {
          const held = heldFakeGatewayFinalText();
          queue.push(held);
          await env.tui.sendText("case 1 longer code");
          held.send("Intro.\n\n```python\nFIRST_AAA\n");
          await env.tui.waitForText("Writing code… 1 line", TIMEOUT);
          held.send("```\n\nMiddleLong.\n\n```rust\nSECOND_1111_2222_3333\nSECOND_LINE_TWO\n");
          await env.tui.waitForPane(
            (p) => p.includes("MiddleLong.") && p.includes("Writing code… 2 lines"),
            TIMEOUT,
          );
          await env.tui.sendInterruptEscapePair(TIMEOUT);
          await waitForCancelledAfter(env.tui, "MiddleLong.");
          held.dispose();
          assertAfterMarker(
            await env.tui.captureFullScrollback(),
            "MiddleLong.",
            ["rust", "SECOND_1111_2222_3333", "SECOND_LINE_TWO"],
            ["FIRST_AAA", "python"],
            `longer code (trace=${env.tracePath})`,
          );
        }

        // 2. Equal-length, equal-line-count go block after python (Esc Esc cancel ensures queue drain).
        {
          const held = heldFakeGatewayFinalText();
          queue.push(held);
          await env.tui.sendText("case 2 equal code");
          held.send("StartEq.\n\n```python\nALPHA1234\n");
          await env.tui.waitForPane(
            (p) => p.includes("StartEq.") && p.includes("Writing code… 1 line"),
            TIMEOUT,
          );
          held.send("```\n\nMiddleEq.\n\n```go\nOMEGA9876\n");
          await env.tui.waitForPane(
            (p) => p.includes("MiddleEq.") && p.includes("Writing code… 1 line"),
            TIMEOUT,
          );
          await env.tui.sendInterruptEscapePair(TIMEOUT);
          await waitForCancelledAfter(env.tui, "MiddleEq.");
          held.dispose();
          assertAfterMarker(
            await env.tui.captureFullScrollback(),
            "MiddleEq.",
            ["go", "OMEGA9876"],
            ["ALPHA1234", "python"],
            `equal code (trace=${env.tracePath})`,
          );
        }

        // 3. Longer second table after closing first table in one chunk (Ctrl+C cancel).
        {
          const held = heldFakeGatewayFinalText();
          queue.push(held);
          await env.tui.sendText("case 3 table");
          held.send("BeforeTbl.\n\n| K | V |\n|---|---|\n| a | 1 |\n");
          await env.tui.waitForPane(
            (p) => p.includes("BeforeTbl.") && p.includes("Writing table… 3 rows"),
            TIMEOUT,
          );
          held.send("\nBetweenTbl.\n\n| NameCol | ValueCol |\n|---------|----------|\n| zebra | 999 |\n| yak | 888 |\n");
          await env.tui.waitForPane(
            (p) => p.includes("BetweenTbl.") && p.includes("Writing table… 4 rows"),
            TIMEOUT,
          );
          await env.tui.sendKeys("C-c");
          await waitForCancelledAfter(env.tui, "BetweenTbl.");
          held.dispose();
          assertAfterMarker(
            await env.tui.captureFullScrollback(),
            "BetweenTbl.",
            ["NameCol", "ValueCol", "zebra", "yak"],
            ["│ K "],
            `table longer (trace=${env.tracePath})`,
          );
        }

        // 4. code -> table -> code inside one chunk (Ctrl+C cancel).
        {
          const held = heldFakeGatewayFinalText();
          queue.push(held);
          await env.tui.sendText("case 4 code table code");
          held.send("LeadCtc.\n\n```python\nCTC_FIRST_1\n");
          await env.tui.waitForPane(
            (p) => p.includes("LeadCtc.") && p.includes("Writing code… 1 line"),
            TIMEOUT,
          );
          held.send(
            "```\n\n| TCol | TVal |\n|---|---|\n| m | 7 |\n\nAfterCtcTbl.\n\n```zig\nCTC_SECOND_LONG_LINE\nCTC_SECOND_2\n",
          );
          await env.tui.waitForPane(
            (p) => p.includes("AfterCtcTbl.") && p.includes("Writing code… 2 lines"),
            TIMEOUT,
          );
          await env.tui.sendKeys("C-c");
          await waitForCancelledAfter(env.tui, "AfterCtcTbl.");
          held.dispose();
          assertAfterMarker(
            await env.tui.captureFullScrollback(),
            "AfterCtcTbl.",
            ["zig", "CTC_SECOND_LONG_LINE", "CTC_SECOND_2"],
            ["CTC_FIRST_1", "python"],
            `code->table->code (trace=${env.tracePath})`,
          );
        }

        expect(readFileSync(env.stderrPath, "utf8")).toBe("");
      } finally {
        for (const h of queue) h.dispose();
        await env.dispose();
      }

      // 5. SIGTERM exit flush after same-chunk close python + open longer rust.
      const sigHeld = heldFakeGatewayFinalText();
      const sigEnv = await launchHeldSession("fx-held-reset-sigterm-", () => sigHeld.response, true);
      try {
        await sigEnv.tui.sendText("case 5 sigterm");
        sigHeld.send("SigIntro.\n\n```python\nSIG_FIRST_1\n");
        await sigEnv.tui.waitForText("Writing code… 1 line", TIMEOUT);
        sigHeld.send("```\n\nSigMid.\n\n```rust\nSIG_SECOND_1111_2222\nSIG_SECOND_TWO\n");
        await sigEnv.tui.waitForPane(
          (p) => p.includes("SigMid.") && p.includes("Writing code… 2 lines"),
          TIMEOUT,
        );
        const pid = sigEnv.tui.processPid();
        expect(pid).toBeGreaterThan(0);
        process.kill(pid, "SIGTERM");
        await waitForCondition(() => !sigEnv.tui.isPaneAlive(), "sigterm exit", TIMEOUT);
        sigHeld.dispose();
        assertAfterMarker(
          await sigEnv.tui.captureFullScrollback(),
          "SigMid.",
          ["rust", "SIG_SECOND_1111_2222", "SIG_SECOND_TWO"],
          ["SIG_FIRST_1", "python"],
          `sigterm longer code (trace=${sigEnv.tracePath})`,
        );
      } finally {
        sigHeld.dispose();
        await sigEnv.dispose();
      }
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "same-chunk close and reopen fuzz across 22 fixed seeds (code/table, lengths, splits, cancel methods)",
    async () => {
      const langs = ["python", "rust", "go", "zig", "sh", "ts"] as const;

      type Trial = {
        seed: number;
        sep: string;
        lead: string;
        chunks: Array<{ text: string; wait: (p: string) => boolean }>;
        cancel: "cc" | "esc" | "sigterm";
        mustContain: string[];
        mustNotContain: string[];
        summary: string;
      };

      function buildTrial(seed: number, forceSigterm: boolean): Trial {
        const rng = makeMulberry32(0x13572468 + seed * 97);
        const tag = `S${String(seed).padStart(2, "0")}`;
        const lead = `${tag}LEAD`;
        const sep = `${tag}SEP`;
        const pattern = Math.floor(rng() * 3); // 0: code->code, 1: table->table, 2: code->table->code
        const sizeRel = forceSigterm ? 2 : Math.floor(rng() * 3); // 0: shorter, 1: equal, 2: longer
        const extraFirstChunk = !forceSigterm && rng() < 0.35;

        const lang1 = langs[Math.floor(rng() * langs.length)]!;
        let lang2 = langs[Math.floor(rng() * langs.length)]!;
        if (lang2 === lang1) lang2 = langs[(langs.indexOf(lang1) + 1) % langs.length]!;

        let first: HeldFuzzBlock;
        let second: HeldFuzzBlock;
        let midInline = "";
        if (pattern === 1) {
          const h1: [string, string] = [`${tag}A`, `${tag}B`];
          const r1: Array<[string, string]> =
            sizeRel === 0
              ? [[`${tag}1X`, "11"], [`${tag}2X`, "22"], [`${tag}3X`, "33"]]
              : [[`${tag}1X`, "11"]];
          const h2: [string, string] = sizeRel === 1 ? [`${tag}C`, `${tag}D`] : [`${tag}H1`, `${tag}H2`];
          const r2: Array<[string, string]> =
            sizeRel === 0
              ? [[`${tag}Z1`, "9"]]
              : sizeRel === 1
                ? [[`${tag}Z1`, "99"]]
                : [[`${tag}Z1`, "999"], [`${tag}Z2`, "888"]];
          first = buildTableBlock(h1, r1, []);
          second = buildTableBlock(h2, r2, [`│ ${tag}A`, `${tag}1X`]);
        } else {
          const lines1 =
            sizeRel === 0
              ? [`${tag}_LONG_FIRST_LINE_1234`, `${tag}_EXTRA_LINE`]
              : [`${tag}_A12345`];
          const lines2 =
            sizeRel === 0
              ? [`${tag}_OK`]
              : sizeRel === 1
                ? [`${tag}_B98765`]
                : [`${tag}_SECOND_LONG_LINE_999`, `${tag}_LINE_TWO`];
          first = buildCodeBlock(lang1, lines1, []);
          second = buildCodeBlock(lang2, lines2, [...lines1, lang1]);
          if (pattern === 2) {
            midInline = `\n| ${tag}M1 | ${tag}M2 |\n| --- | --- |\n| p | 5 |\n\n`;
          }
        }

        const sameStatus = first.kind === second.kind && first.count === second.count;
        const cancel: "cc" | "esc" | "sigterm" = forceSigterm
          ? "sigterm"
          : sameStatus
            ? "esc"
            : rng() < 0.5
              ? "cc"
              : "esc";

        const chunks: Array<{ text: string; wait: (p: string) => boolean }> = [];
        if (extraFirstChunk) {
          const pre = `${tag}PRE`;
          chunks.push({
            text: `${pre}\n\n\`\`\`sh\n${tag}_INLINE_DONE\n\`\`\`\n\n${lead}\n\n${first.openText}`,
            wait: (p) => p.includes(lead) && p.includes(first.status),
          });
        } else {
          chunks.push({
            text: `${lead}\n\n${first.openText}`,
            wait: (p) => p.includes(lead) && p.includes(first.status),
          });
        }
        chunks.push({
          text: `${first.closeText}\n${midInline}${sep}\n\n${second.openText}`,
          wait: (p) => p.includes(sep) && p.includes(second.status),
        });

        const summary = `seed=${seed} pattern=${pattern} sizeRel=${sizeRel} extra=${extraFirstChunk} cancel=${cancel} langs=${first.lang || "tbl"}->${second.lang || "tbl"}`;
        return {
          seed,
          sep,
          lead,
          chunks,
          cancel,
          mustContain: second.mustContain,
          mustNotContain: second.mustNotContain,
          summary,
        };
      }

      const runInteractiveBatch = async (seeds: number[], batchName: string) => {
        const queue: Array<ReturnType<typeof heldFakeGatewayFinalText>> = [];
        let reqIdx = 0;
        const env = await launchHeldSession(`fx-held-fuzz-${batchName}-`, () => {
          const entry = queue[reqIdx++];
          if (!entry) throw new Error(`${batchName}: unexpected request #${reqIdx}`);
          return entry.response;
        });
        try {
          for (const seed of seeds) {
            const trial = buildTrial(seed, false);
            const held = heldFakeGatewayFinalText();
            queue.push(held);
            try {
              await env.tui.sendText(`fuzz ${seed}`);
              for (const chunk of trial.chunks) {
                held.send(chunk.text);
                await env.tui.waitForPane(chunk.wait, TIMEOUT);
              }
              if (trial.cancel === "esc") {
                await env.tui.sendInterruptEscapePair(TIMEOUT);
              } else {
                await env.tui.sendKeys("C-c");
              }
              await waitForCancelledAfter(env.tui, trial.sep);
              held.dispose();
              assertAfterMarker(
                await env.tui.captureFullScrollback(),
                trial.sep,
                trial.mustContain,
                trial.mustNotContain,
                `${trial.summary} (trace=${env.tracePath})`,
              );
            } catch (error) {
              held.dispose();
              throw new Error(`${trial.summary} failed (trace=${env.tracePath}): ${error instanceof Error ? error.message : String(error)}`);
            }
          }
          expect(readFileSync(env.stderrPath, "utf8")).toBe("");
        } finally {
          for (const h of queue) h.dispose();
          await env.dispose();
        }
      };

      const runSigtermSeeds = async (seeds: number[]) => {
        for (const seed of seeds) {
          const trial = buildTrial(seed, true);
          const held = heldFakeGatewayFinalText();
          const env = await launchHeldSession(`fx-held-fuzz-sig-${seed}-`, () => held.response, true);
          try {
            await env.tui.sendText(`fuzz sig ${seed}`);
            for (const chunk of trial.chunks) {
              held.send(chunk.text);
              await env.tui.waitForPane(chunk.wait, TIMEOUT);
            }
            const pid = env.tui.processPid();
            expect(pid).toBeGreaterThan(0);
            process.kill(pid, "SIGTERM");
            await waitForCondition(() => !env.tui.isPaneAlive(), `${trial.summary} exit`, TIMEOUT);
            held.dispose();
            assertAfterMarker(
              await env.tui.captureFullScrollback(),
              trial.sep,
              trial.mustContain,
              trial.mustNotContain,
              `${trial.summary} (trace=${env.tracePath})`,
            );
          } catch (error) {
            held.dispose();
            throw new Error(`${trial.summary} failed (trace=${env.tracePath}): ${error instanceof Error ? error.message : String(error)}`);
          } finally {
            await env.dispose();
          }
        }
      };

      await Promise.all([
        runInteractiveBatch([0, 1, 2, 3, 4, 5, 6, 7, 8, 9], "b0"),
        runInteractiveBatch([10, 11, 12, 13, 14, 15, 16, 17, 18, 19], "b1"),
        runSigtermSeeds([20, 21]),
      ]);
    },
    120_000,
  );
});
