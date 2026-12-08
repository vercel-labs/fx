import { afterEach, describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { savedSession, savedText, savedToolResults } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;

interface ControlWait {
  schema: number;
  session_id: string;
  wait_id: string;
  kind: "question" | "approval" | "route_recovery" | "mcp_elicitation";
  source: string;
  request_id?: number;
  questions?: Array<{
    question: string;
    options: Array<{ label: string; description?: string | null }>;
  }>;
  approval?: {
    tool_name: string;
    summary: string;
    choices: string[];
  };
}

interface ControlAck {
  id: string;
  op: string;
  status: "applied" | "rejected" | "busy";
  reason?: string | null;
}

function gatewayEnv(
  home: string,
  gateway: ReturnType<typeof startDynamicFakeGateway>,
  extra: Record<string, string | undefined> = {},
) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-control-dir-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
    ...extra,
  };
}

async function waitFor<T>(
  label: string,
  probe: () => T | null | undefined,
  timeoutMs = TIMEOUT,
): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = probe();
    if (value !== null && value !== undefined) return value;
    await Bun.sleep(40);
  }
  throw new Error(`Timed out waiting for ${label}`);
}

async function waitForSessionControlDir(controlRoot: string): Promise<{
  sessionId: string;
  dir: string;
}> {
  return waitFor("session control dir", () => {
    if (!existsSync(controlRoot)) return null;
    const entries = readdirSync(controlRoot).filter((name) => !name.startsWith("."));
    if (entries.length !== 1) return null;
    const sessionId = entries[0]!;
    const dir = join(controlRoot, sessionId);
    if (!existsSync(join(dir, "inbox")) || !existsSync(join(dir, "acks"))) return null;
    return { sessionId, dir };
  });
}

function dropCommand(sessionControlDir: string, id: string, payload: Record<string, unknown>) {
  const tmpPath = join(sessionControlDir, "inbox", `.${id}.tmp`);
  const finalPath = join(sessionControlDir, "inbox", `${id}.json`);
  writeFileSync(tmpPath, JSON.stringify({ id, ...payload }));
  renameSync(tmpPath, finalPath);
}

async function waitForAck(sessionControlDir: string, id: string): Promise<ControlAck> {
  const ackPath = join(sessionControlDir, "acks", `${id}.json`);
  return waitFor(`ack ${id}`, () => {
    if (!existsSync(ackPath)) return null;
    return JSON.parse(readFileSync(ackPath, "utf8")) as ControlAck;
  });
}

async function waitForWaitJson(sessionControlDir: string): Promise<ControlWait> {
  const waitPath = join(sessionControlDir, "wait.json");
  return waitFor("wait.json", () => {
    if (!existsSync(waitPath)) return null;
    return JSON.parse(readFileSync(waitPath, "utf8")) as ControlWait;
  });
}

function processAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

/// Stops fx the way a lost sandbox or a closed laptop does: no clean exit.
async function killFx(session: TmuxSession) {
  const pid = session.processPid();
  process.kill(pid, "SIGKILL");
  await waitFor("fx to exit", () => (processAlive(pid) ? null : true), 10_000);
  await session.kill();
}

describe.skipIf(SKIP)("tui: --control-dir external control channel", () => {
  let active: TmuxSession | null = null;
  let gateway: ReturnType<typeof startDynamicFakeGateway> | null = null;
  let root: string | null = null;

  afterEach(async () => {
    if (active) {
      await active.kill();
      active = null;
    }
    if (gateway) {
      gateway.stop();
      gateway = null;
    }
    if (root) {
      rmSync(root, { recursive: true, force: true });
      root = null;
    }
  });

  test(
    "answers multi-question ask_user_question, rejects stale wait_id, sends prompt without disturbing draft, and quits cleanly without typing",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-q-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      let toolResultSeen = "";
      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("CONTROL_FOLLOWUP_PROMPT")) {
          return fakeGatewayFinalText("CONTROL_FOLLOWUP_REPLY_OK");
        }
        if (body.includes("custom freeform choice")) {
          toolResultSeen = body;
          return fakeGatewayFinalText("CONTROL_QUESTION_DONE_OK");
        }
        if (body.includes("Ask two questions now")) {
          return fakeGatewayToolCall("ctrl_ask_1", "ask_user_question", {
            questions: [
              {
                question: "Which build?",
                options: [
                  { label: "Release", description: "Optimized build" },
                  { label: "Debug", description: "Fast compile" },
                ],
              },
              {
                question: "Any note?",
                options: [
                  { label: "None", description: "No extra note" },
                  { label: "Ship fast", description: "High priority" },
                ],
              },
            ],
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      active = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --control-dir ${shellQuote(controlRoot)}`,
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);

      // The first prompt arrives through the control dir, with no typing.
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(dir, "cmd-start", {
        op: "send_prompt",
        text: "Ask two questions now",
      });
      const startAck = await waitForAck(dir, "cmd-start");
      expect(startAck.status).toBe("applied");

      // wait.json appears with both questions and all options.
      const waitState = await waitForWaitJson(dir);
      expect(waitState.schema).toBe(1);
      expect(waitState.session_id).toBe(sessionId);
      expect(waitState.kind).toBe("question");
      expect(waitState.questions?.length).toBe(2);
      expect(waitState.questions?.[0]?.question).toBe("Which build?");
      expect(waitState.questions?.[0]?.options.map((o) => o.label)).toEqual(["Release", "Debug"]);
      expect(waitState.questions?.[1]?.question).toBe("Any note?");

      // Stale wait_id is rejected without closing the prompt.
      dropCommand(dir, "cmd-stale", {
        op: "answer_question",
        wait_id: "wrong-wait-id",
        answers: ["Release", "None"],
      });
      const staleAck = await waitForAck(dir, "cmd-stale");
      expect(staleAck.status).toBe("rejected");
      expect(staleAck.reason).toBe("wrong_wait_id");

      // Symlinked inbox command file is ignored safely (never crashes).
      const outsideFile = join(root, "outside.json");
      writeFileSync(outsideFile, JSON.stringify({ id: "cmd-sym", op: "quit", mode: "now" }));
      symlinkSync(outsideFile, join(dir, "inbox", "cmd-sym.json"));

      // Real answer with option label + custom freeform text resolves both questions without typing.
      dropCommand(dir, "cmd-answer", {
        op: "answer_question",
        wait_id: waitState.wait_id,
        answers: ["Release", "custom freeform choice"],
      });
      const answerAck = await waitForAck(dir, "cmd-answer");
      expect(answerAck.status).toBe("applied");

      await active.waitForReplyAndTurnEnd("CONTROL_QUESTION_DONE_OK", TIMEOUT);
      expect(toolResultSeen).toContain("Release");
      expect(toolResultSeen).toContain("custom freeform choice");
      await waitFor("wait.json removed", () => (!existsSync(join(dir, "wait.json")) ? true : null));
      expect(existsSync(join(dir, "acks", "cmd-sym.json"))).toBe(false);

      // Typing a draft into the composer is preserved when send_prompt delivers an external prompt.
      await active.sendLiteralText("MY_UNSENT_DRAFT");
      await active.waitForText("MY_UNSENT_DRAFT", TIMEOUT);
      dropCommand(dir, "cmd-followup", {
        op: "send_prompt",
        text: "CONTROL_FOLLOWUP_PROMPT",
        if_idle: true,
      });
      const followAck = await waitForAck(dir, "cmd-followup");
      expect(followAck.status).toBe("applied");
      await active.waitForReplyAndTurnEnd("CONTROL_FOLLOWUP_REPLY_OK", TIMEOUT);
      const paneAfter = await active.capturePane();
      expect(paneAfter).toContain("MY_UNSENT_DRAFT");

      // Clean quit through control dir removes wait.json and exits fx with clean stderr.
      dropCommand(dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      const quitAck = await waitForAck(dir, "cmd-quit");
      expect(quitAck.status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "FX_CONTROL_DIR exposes approval prompt in wait.json and answers it without typing",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-a-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      let deniedSeen = false;
      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("denied") || body.includes("Denied") || body.includes("rejected")) {
          deniedSeen = true;
          return fakeGatewayFinalText("CONTROL_APPROVAL_DENIED_OK");
        }
        if (body.includes("Run a command now")) {
          return fakeGatewayToolCall("ctrl_shell_1", "shell", {
            action: "run",
            command: "echo CONTROL_SHOULD_NOT_RUN",
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      active = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --ask`,
        cwd: workspace,
        env: gatewayEnv(home, gateway, { FX_CONTROL_DIR: controlRoot }),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);

      const { dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(dir, "cmd-run", { op: "send_prompt", text: "Run a command now" });
      expect((await waitForAck(dir, "cmd-run")).status).toBe("applied");

      const waitState = await waitForWaitJson(dir);
      expect(waitState.kind).toBe("approval");
      expect(typeof waitState.request_id).toBe("number");
      expect(waitState.approval?.tool_name).toBe("shell");

      // An allow that does not name the request it allows is refused, and the
      // approval stays open.
      dropCommand(dir, "cmd-allow-no-id", { op: "answer_approval", decision: "allow_once" });
      const noIdAck = await waitForAck(dir, "cmd-allow-no-id");
      expect(noIdAck.status).toBe("rejected");
      expect(noIdAck.reason).toBe("invalid_command");
      expect(existsSync(join(dir, "rejected", "cmd-allow-no-id.json"))).toBe(true);

      // A command over the size cap and one whose id is not its file name are
      // refused under the file's name and kept in rejected/.
      dropCommand(dir, "cmd-too-big", { op: "send_prompt", text: "x".repeat(300 * 1024) });
      const bigAck = await waitForAck(dir, "cmd-too-big");
      expect(bigAck.status).toBe("rejected");
      expect(bigAck.reason).toBe("command_too_large");
      expect(existsSync(join(dir, "rejected", "cmd-too-big.json"))).toBe(true);
      writeFileSync(join(dir, "inbox", ".cmd-renamed.tmp"), JSON.stringify({ id: "cmd-other-name", op: "quit" }));
      renameSync(join(dir, "inbox", ".cmd-renamed.tmp"), join(dir, "inbox", "cmd-renamed.json"));
      const renamedAck = await waitForAck(dir, "cmd-renamed");
      expect(renamedAck.status).toBe("rejected");
      expect(renamedAck.reason).toBe("id_not_file_name");
      expect(existsSync(join(dir, "rejected", "cmd-renamed.json"))).toBe(true);
      expect(existsSync(join(dir, "wait.json"))).toBe(true);

      dropCommand(dir, "cmd-deny", {
        op: "answer_approval",
        request_id: waitState.request_id,
        decision: "deny",
      });
      expect((await waitForAck(dir, "cmd-deny")).status).toBe("applied");

      await active.waitForReplyAndTurnEnd("CONTROL_APPROVAL_DENIED_OK", TIMEOUT);
      expect(deniedSeen).toBe(true);
      await waitFor("wait.json removed", () => (!existsSync(join(dir, "wait.json")) ? true : null));

      dropCommand(dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(dir, "cmd-quit")).status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a control dir fx cannot use says so once and fx writes nothing through it",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-s-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const target = join(root, "elsewhere");
      const linked = join(root, "linked-control");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(target, { recursive: true });
      symlinkSync(target, linked);
      writeFileSync(stderrPath, "");
      gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("UNEXPECTED"));

      active = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --control-dir ${shellQuote(linked)}`,
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);
      const pane = await active.waitForText("could not use the control dir", TIMEOUT);
      expect(pane.split("could not use the control dir").length - 1).toBe(1);
      expect(readdirSync(target)).toEqual([]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "after a clean quit with a two-question ask open, an answer by call_id with the old wait_id that waits before the resume answers the ask",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-c-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const callId = "ctrl_ask_clean_1";

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("CLEAN_BLUE_7731") && body.includes("CLEAN_TWO_7731")) {
          return fakeGatewayFinalText("CONTROL_CLEAN_RESUME_OK");
        }
        if (body.includes("Ask two before the quit")) {
          return fakeGatewayToolCall(callId, "ask_user_question", {
            questions: [
              { question: "Which color?", options: [{ label: "Red" }, { label: "CLEAN_BLUE_7731" }] },
              { question: "How many?", options: [{ label: "One" }, { label: "CLEAN_TWO_7731" }] },
            ],
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      const launch = async (args: string, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} ${args} --control-dir ${shellQuote(controlRoot)}`,
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        return stderrPath;
      };

      await launch("", "first");
      await active!.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(dir, "cmd-ask", { op: "send_prompt", text: "Ask two before the quit" });
      expect((await waitForAck(dir, "cmd-ask")).status).toBe("applied");
      const oldWait = await waitForWaitJson(dir);
      expect(oldWait.questions?.length).toBe(2);
      dropCommand(dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(dir, "cmd-quit")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;

      // The answer is in inbox/ before the resumed fx starts, and still names
      // the wait id of the process that quit.
      dropCommand(dir, "cmd-clean-answer", {
        op: "answer_question",
        call_id: callId,
        wait_id: oldWait.wait_id,
        answers: ["CLEAN_BLUE_7731", "CLEAN_TWO_7731"],
      });

      const secondStderr = await launch(`--resume ${shellQuote(sessionId)}`, "second");
      const ack = await waitForAck(dir, "cmd-clean-answer");
      expect(ack).toEqual({ id: "cmd-clean-answer", op: "answer_question", status: "applied", reason: null });
      await active!.waitForReplyAndTurnEnd("CONTROL_CLEAN_RESUME_OK", TIMEOUT);
      expect(existsSync(join(dir, "rejected", "cmd-clean-answer.json"))).toBe(false);
      expect(existsSync(join(dir, "inbox", "cmd-clean-answer.json"))).toBe(false);

      dropCommand(dir, "cmd-quit-2", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(dir, "cmd-quit-2")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;
      expect(readFileSync(secondStderr, "utf8")).toBe("");
      const results = savedToolResults((await savedSession(home, sessionId)).history).filter(
        (result) => result.tool_call_id === callId,
      );
      expect(results).toHaveLength(1);
      expect(results[0].status).toBe("success");
      expect(results[0].output).toContain("CLEAN_BLUE_7731");
      expect(results[0].output).toContain("CLEAN_TWO_7731");
    },
    TIMEOUT * 4,
  );

  test(
    "an answer that waits in inbox/ while fx is down answers the open ask_user_question call on resume and stays in the session",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-r-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const unfinished = "may have partly run";
      const callId = "ctrl_ask_resume_1";
      const answer = "RESUMED_ANSWER_5521";

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("CONTROL_AFTER_RESUME_CHECK")) return fakeGatewayFinalText("CONTROL_AFTER_RESUME_OK");
        if (body.includes(answer)) return fakeGatewayFinalText("CONTROL_RESUME_DONE_OK");
        if (body.includes("Ask before the restart")) {
          return fakeGatewayToolCall(callId, "ask_user_question", {
            questions: [
              {
                question: "Which branch?",
                options: [
                  { label: "Main", description: "Ship from main" },
                  { label: "Feature", description: "Ship from the feature branch" },
                ],
              },
            ],
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      const launch = async (args: string, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} ${args} --control-dir ${shellQuote(controlRoot)}`,
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        await active.waitForComposer(TIMEOUT);
        return stderrPath;
      };

      await launch("", "first");
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(dir, "cmd-ask", { op: "send_prompt", text: "Ask before the restart" });
      expect((await waitForAck(dir, "cmd-ask")).status).toBe("applied");
      expect((await waitForWaitJson(dir)).kind).toBe("question");
      await killFx(active!);
      active = null;

      // While fx is down, the answer for the open call and one for a call that
      // is not open wait in inbox/.
      dropCommand(dir, "cmd-resume", { op: "answer_question", call_id: callId, answers: [answer] });
      dropCommand(dir, "cmd-other-call", { op: "answer_question", call_id: "not_open_call", answers: ["Main"] });

      const before = gateway.requests.length;
      const secondStderr = await launch(`--resume ${shellQuote(sessionId)}`, "second");
      const resumeAck = await waitForAck(dir, "cmd-resume");
      expect(resumeAck.status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_RESUME_DONE_OK", TIMEOUT);
      const continued = gateway.requests.slice(before).find((request) => request.body.includes(answer));
      expect(continued).toBeTruthy();
      expect(continued!.body).not.toContain(unfinished);
      expect(existsSync(join(dir, "inbox", "cmd-resume.json"))).toBe(false);

      // A command that was not applied keeps its file in rejected/ beside its ack.
      const otherAck = await waitForAck(dir, "cmd-other-call");
      expect(otherAck.status).toBe("rejected");
      expect(otherAck.reason).toBe("wrong_call_id");
      await waitFor("rejected command kept", () => (existsSync(join(dir, "rejected", "cmd-other-call.json")) ? true : null));
      expect(existsSync(join(dir, "inbox", "cmd-other-call.json"))).toBe(false);

      dropCommand(dir, "cmd-quit-2", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(dir, "cmd-quit-2")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;
      expect(readFileSync(secondStderr, "utf8")).toBe("");

      // The session keeps the answer as the call's result, so a later resume
      // still sends it, not the note that the call may have partly run.
      const results = savedToolResults((await savedSession(home, sessionId)).history).filter(
        (result) => result.tool_call_id === callId,
      );
      expect(results).toHaveLength(1);
      expect(results[0].status).toBe("success");
      expect(results[0].output).toContain(answer);
      expect(savedText(home, sessionId)).toContain(answer);

      await launch(`--resume ${shellQuote(sessionId)}`, "third");
      dropCommand(dir, "cmd-check", { op: "send_prompt", text: "CONTROL_AFTER_RESUME_CHECK" });
      expect((await waitForAck(dir, "cmd-check")).status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_AFTER_RESUME_OK", TIMEOUT);
      const later = gateway.requests.find((request) => request.body.includes("CONTROL_AFTER_RESUME_CHECK"));
      expect(later!.body).toContain(answer);
      expect(later!.body).not.toContain(unfinished);
    },
    TIMEOUT * 4,
  );
});
