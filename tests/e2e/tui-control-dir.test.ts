import { afterEach, describe, expect, test } from "bun:test";
import { createHmac, randomBytes } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { stripCarriedContextNotes } from "./tool-result-json";
import { spawnFxSync } from "./fx-spawn";
import { savedSession, savedText, savedToolResults, sessionDir } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  shellQuote,
  startDynamicFakeGateway,
  startUpgradeServer,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable();
const MCP_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const TIMEOUT = 30_000;

interface ControlWait {
  schema: number;
  session_id: string;
  wait_id: string;
  kind: "question" | "approval" | "route_recovery" | "mcp_elicitation" | "compaction";
  source: string;
  request_id?: number;
  questions?: Array<{
    question: string;
    options: Array<{ label: string; description?: string | null }>;
  }>;
  approval?: {
    tool_name: string;
    summary: string;
    label?: string;
    explanation?: string | null;
    subagent?: string | null;
    mcp?: { server: string; tool: string } | null;
    arguments_preview?: string | null;
    choices: string[];
  };
}

interface ControlAck {
  id: string;
  op: string;
  status: "applied" | "rejected" | "busy";
  reason?: string | null;
}

type SealedKind = "command" | "wait" | "ack";

const SEAL_LABEL: Record<SealedKind, string> = {
  command: "fx-control-command-v1",
  wait: "fx-control-wait-v1",
  ack: "fx-control-ack-v1",
};

/// Starts a program with fd 3 as one end of a Unix socket pair whose other
/// end has already sent the key file's bytes and closed, as a controller
/// hands fx its key: `python3 <helper> <key file> <program> <args...>`.
const KEY_SOCKET_LAUNCHER = `import os, socket, sys
key_path, program = sys.argv[1], sys.argv[2]
ours, theirs = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
with open(key_path, "rb") as key_file:
    ours.sendall(key_file.read())
ours.close()
os.dup2(theirs.fileno(), 3)
if theirs.fileno() != 3:
    theirs.close()
os.execv(program, sys.argv[2:])
`;

/// The signer side of the control dir, as fx-manager implements it: one fresh
/// key per launch, handed to fx over a Unix socket on fd 3, and HMAC-SHA256
/// over `label 0x00 session_id 0x00 payload`.
class Controller {
  readonly key = randomBytes(32);
  readonly keyPath: string;
  readonly launcherPath: string;

  constructor(dir: string, name: string, keyText?: string) {
    this.keyPath = join(dir, `${name}.key`);
    writeFileSync(this.keyPath, keyText ?? `${this.key.toString("hex")}\n`, { mode: 0o600 });
    this.launcherPath = join(dir, "key-socket-launcher.py");
    writeFileSync(this.launcherPath, KEY_SOCKET_LAUNCHER);
  }

  /// The pane command that starts `program` with `args` on a control root,
  /// its key fd a socket that holds the key.
  command(program: string, args: string, controlRoot: string): string {
    return `python3 ${shellQuote(this.launcherPath)} ${shellQuote(this.keyPath)} ${shellQuote(program)} ${args} --control-dir ${shellQuote(controlRoot)} --control-key-fd 3`;
  }

  mac(kind: SealedKind, sessionId: string, payload: string): string {
    return createHmac("sha256", this.key)
      .update(SEAL_LABEL[kind])
      .update("\0")
      .update(sessionId)
      .update("\0")
      .update(payload)
      .digest("hex");
  }

  seal(kind: SealedKind, sessionId: string, payload: string): string {
    return `${JSON.stringify({ payload, mac: this.mac(kind, sessionId, payload) })}\n`;
  }

  /// The payload of a file fx sealed, or null when its MAC does not verify.
  open<T>(kind: SealedKind, sessionId: string, text: string): T | null {
    const envelope = JSON.parse(text) as { payload?: unknown; mac?: unknown };
    if (typeof envelope.payload !== "string" || envelope.mac !== this.mac(kind, sessionId, envelope.payload)) return null;
    return JSON.parse(envelope.payload) as T;
  }
}

function gatewayEnv(home: string, gateway: ReturnType<typeof startDynamicFakeGateway>) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-control-dir-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
  };
}

async function waitFor<T>(label: string, probe: () => T | null | undefined, timeoutMs = TIMEOUT): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = probe();
    if (value !== null && value !== undefined) return value;
    // The poll step between reads of files fx writes.
    await Bun.sleep(40);
  }
  throw new Error(`Timed out waiting for ${label}`);
}

async function waitForSessionControlDir(controlRoot: string): Promise<{ sessionId: string; dir: string }> {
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

/// Writes a command signed by `ctrl` into inbox/, atomically, named by its id.
function dropCommand(ctrl: Controller, sessionId: string, dir: string, id: string, fields: Record<string, unknown>) {
  const tmpPath = join(dir, "inbox", `.${id}.tmp`);
  writeFileSync(tmpPath, ctrl.seal("command", sessionId, JSON.stringify({ id, ...fields })));
  renameSync(tmpPath, join(dir, "inbox", `${id}.json`));
}

async function waitForAck(ctrl: Controller, sessionId: string, dir: string, id: string): Promise<ControlAck> {
  const ackPath = join(dir, "acks", `${id}.json`);
  return waitFor(`ack ${id}`, () => {
    if (!existsSync(ackPath)) return null;
    const ack = ctrl.open<ControlAck>("ack", sessionId, readFileSync(ackPath, "utf8"));
    if (!ack) throw new Error(`ack ${id} is not signed by fx`);
    return ack;
  });
}

/// The signed wait.json, once `ready` holds for it. With `ready`, a wait.json
/// an earlier launch signed with its own key reads as not there yet.
async function waitForWaitJson(
  ctrl: Controller,
  sessionId: string,
  dir: string,
  ready?: (wait: ControlWait) => boolean,
): Promise<ControlWait> {
  const waitPath = join(dir, "wait.json");
  return waitFor("wait.json", () => {
    if (!existsSync(waitPath)) return null;
    const wait = ctrl.open<ControlWait>("wait", sessionId, readFileSync(waitPath, "utf8"));
    if (!wait) {
      if (ready) return null;
      throw new Error("wait.json is not signed by fx");
    }
    if (ready && !ready(wait)) return null;
    return wait;
  });
}

/// Each user message's text in a model request, without the runtime context
/// updates fx adds to its end.
function userTexts(body: string): string[] {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  const withoutUpdates = (text: string) => text.replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
  return (request.prompt ?? []).filter((message) => message.role === "user").map((message) => {
    if (typeof message.content === "string") return withoutUpdates(message.content);
    if (!Array.isArray(message.content)) return "";
    return withoutUpdates(message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join(""));
  });
}

/// fx acks a refused command before it moves the file to rejected/.
async function waitForRejected(dir: string, id: string) {
  await waitFor(`${id} kept in rejected/`, () => (existsSync(join(dir, "rejected", `${id}.json`)) ? true : null));
}

function modeOf(path: string): number {
  return statSync(path).mode & 0o777;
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
  // Lets a gateway reply that a test holds go, so the gateway can stop.
  let releaseGates: (() => void) | null = null;

  afterEach(async () => {
    releaseGates?.();
    releaseGates = null;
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
    "answers a two-question ask by signed commands, keeps everything private, refuses replays, and quits cleanly without typing",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-q-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      const ctrl = new Controller(root, "first");

      let toolResultSeen = "";
      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("CONTROL_FOLLOWUP_PROMPT")) return fakeGatewayFinalText("CONTROL_FOLLOWUP_REPLY_OK");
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
        cmd: ctrl.command(FX_BIN, "", controlRoot),
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);

      // The first prompt arrives through the control dir, with no typing.
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      for (const sub of ["", "inbox", "acks", "rejected"]) expect(modeOf(join(dir, sub))).toBe(0o700);
      expect(modeOf(controlRoot)).toBe(0o700);
      dropCommand(ctrl, sessionId, dir, "cmd-start", { op: "send_prompt", text: "Ask two questions now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-start")).status).toBe("applied");
      expect(modeOf(join(dir, "acks", "cmd-start.json"))).toBe(0o600);

      // wait.json appears, signed and private, with both questions and all options.
      const waitState = await waitForWaitJson(ctrl, sessionId, dir);
      expect(modeOf(join(dir, "wait.json"))).toBe(0o600);
      expect(waitState.schema).toBe(1);
      expect(waitState.session_id).toBe(sessionId);
      expect(waitState.kind).toBe("question");
      expect(waitState.questions?.length).toBe(2);
      expect(waitState.questions?.[0]?.question).toBe("Which build?");
      expect(waitState.questions?.[0]?.options.map((o) => o.label)).toEqual(["Release", "Debug"]);
      expect(waitState.questions?.[1]?.question).toBe("Any note?");

      // A prompt sent while the question is open would leave it with no turn to read it.
      dropCommand(ctrl, sessionId, dir, "cmd-prompt-early", { op: "send_prompt", text: "Too early" });
      const earlyAck = await waitForAck(ctrl, sessionId, dir, "cmd-prompt-early");
      expect(earlyAck.status).toBe("busy");
      expect(earlyAck.reason).toBe("prompt_open");

      // A stale wait_id is rejected without closing the prompt.
      dropCommand(ctrl, sessionId, dir, "cmd-stale", { op: "answer_question", wait_id: "wrong-wait-id", answers: ["Release", "None"] });
      const staleAck = await waitForAck(ctrl, sessionId, dir, "cmd-stale");
      expect(staleAck.status).toBe("rejected");
      expect(staleAck.reason).toBe("wrong_wait_id");

      // A symlink in inbox/ is never followed: it is refused and kept in rejected/.
      const outsideFile = join(root, "outside.json");
      writeFileSync(outsideFile, ctrl.seal("command", sessionId, JSON.stringify({ id: "cmd-sym", op: "quit", mode: "now" })));
      symlinkSync(outsideFile, join(dir, "inbox", "cmd-sym.json"));
      const symAck = await waitForAck(ctrl, sessionId, dir, "cmd-sym");
      expect(symAck.status).toBe("rejected");
      expect(symAck.reason).toBe("not_a_file");
      await waitForRejected(dir, "cmd-sym");

      // An option label and custom text answer both questions without typing.
      dropCommand(ctrl, sessionId, dir, "cmd-answer", {
        op: "answer_question",
        wait_id: waitState.wait_id,
        answers: ["Release", "custom freeform choice"],
      });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-answer")).status).toBe("applied");
      await active.waitForReplyAndTurnEnd("CONTROL_QUESTION_DONE_OK", TIMEOUT);
      expect(toolResultSeen).toContain("Release");
      expect(toolResultSeen).toContain("custom freeform choice");
      await waitFor("wait.json removed", () => (!existsSync(join(dir, "wait.json")) ? true : null));

      // send_prompt leaves a draft in the composer alone.
      await active.sendLiteralText("MY_UNSENT_DRAFT");
      await active.waitForText("MY_UNSENT_DRAFT", TIMEOUT);
      dropCommand(ctrl, sessionId, dir, "cmd-followup", { op: "send_prompt", text: "CONTROL_FOLLOWUP_PROMPT", if_idle: true });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-followup")).status).toBe("applied");
      await active.waitForReplyAndTurnEnd("CONTROL_FOLLOWUP_REPLY_OK", TIMEOUT);
      expect(await active.capturePane()).toContain("MY_UNSENT_DRAFT");

      // The same signed command again is a replay: kept in rejected/, its first ack stands, and nothing is sent.
      const followups = () => gateway!.requests.filter((request) => request.body.includes("CONTROL_FOLLOWUP_PROMPT")).length;
      const sentBefore = followups();
      const replay = join(dir, "inbox", ".replay.tmp");
      writeFileSync(replay, ctrl.seal("command", sessionId, JSON.stringify({ id: "cmd-followup", op: "send_prompt", text: "CONTROL_FOLLOWUP_PROMPT" })));
      renameSync(replay, join(dir, "inbox", "cmd-followup.json"));
      await waitFor("replay kept in rejected/", () => (existsSync(join(dir, "rejected", "cmd-followup.json")) ? true : null));
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-followup")).status).toBe("applied");
      expect(followups()).toBe(sentBefore);

      // A clean quit removes wait.json and exits with clean stderr.
      dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "while a subagent's screen is shown, main's answer and cancel from the inbox go to main's transcript, and main's cancel line settles there",
    async () => {
      // The inbox's commands run on their own agent's transcript, not on
      // whichever one the screen holds, so main's lines never land on the
      // subagent's screen, where main's "Cancelling…" line would have nothing
      // to settle it.
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-hidden-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      const ctrl = new Controller(root, "hidden");

      const isMain = (body: string) => userTexts(body).some((text) => text.includes("HIDDEN_MAIN_USER"));
      const ask = (id: string, question: string) =>
        fakeGatewayToolCall(id, "ask_user_question", {
          questions: [{ question, options: [{ label: "HIDDEN_PICKED", description: "Pick this" }, { label: "Other", description: "Not this" }] }],
        });
      // Each question waits in the gateway until the test shows the worker,
      // so main asks it while hidden. A prompt for a hidden agent waits to
      // start until it is on screen, so each turn starts on main's screen.
      const gate = () => {
        let release = () => {};
        const promise = new Promise<void>((resolve) => { release = resolve; });
        return { promise, release };
      };
      const answerGate = gate();
      const cancelGate = gate();
      releaseGates = () => { answerGate.release(); cancelGate.release(); };
      let mainCalls = 0;
      gateway = startDynamicFakeGateway(async (body) => {
        if (!isMain(body)) return fakeGatewayFinalText("HIDDEN_WORKER_DONE");
        mainCalls += 1;
        const latest = userTexts(body).at(-1) ?? "";
        if (body.includes("HIDDEN_PICKED") && latest.includes("HIDDEN_ASK_ANSWER")) return fakeGatewayFinalText("HIDDEN_ANSWERED_OK");
        if (latest.includes("HIDDEN_ASK_ANSWER")) {
          await answerGate.promise;
          return ask("hidden_ask_a", "Which path?");
        }
        if (latest.includes("HIDDEN_ASK_CANCEL")) {
          await cancelGate.promise;
          return ask("hidden_ask_c", "Cancel this one?");
        }
        if (mainCalls === 1) {
          return fakeGatewayToolCall("hidden_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "HIDDEN_WORKER_TASK say done" },
          });
        }
        return fakeGatewayFinalText("HIDDEN_MAIN_IDLE");
      });

      active = await TmuxSession.create({
        cmd: ctrl.command(FX_BIN, "", controlRoot),
        cwd: workspace,
        env: { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: "auto" },
        stderrPath,
        width: 120,
        height: 40,
      });
      await active.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);

      dropCommand(ctrl, sessionId, dir, "cmd-start", { op: "send_prompt", text: "HIDDEN_MAIN_USER start the worker" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-start")).status).toBe("applied");
      await active.waitForPane((pane) => pane.includes("worker finished") && pane.includes("HIDDEN_MAIN_IDLE"), TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      const workerScreen = (pane: string) => / {2,}worker \u00b7 /.test(pane) && pane.includes("HIDDEN_WORKER_DONE");
      // Down opens the agent list on the row of the agent on screen; main's
      // row is first and the worker's second.
      const show = async (agent: "main" | "worker") => {
        await active!.sendKeys("Down");
        await active!.waitForText("enter switch", 10_000);
        await active!.sendKeys(agent === "main" ? "Up" : "Down");
        await active!.sendKeys("Enter");
        if (agent === "worker") await active!.waitForPane(workerScreen, 15_000);
        else await active!.waitForPane((pane) => !/ {2,}worker \u00b7 /.test(pane) && !pane.includes("enter switch"), 15_000);
      };

      // Main's turn starts on its own screen, and its question comes while
      // the worker is on screen; the inbox answers it.
      dropCommand(ctrl, sessionId, dir, "cmd-ask-a", { op: "send_prompt", text: "HIDDEN_ASK_ANSWER now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-ask-a")).status).toBe("applied");
      await active.waitForText("HIDDEN_ASK_ANSWER now", TIMEOUT);
      await show("worker");
      answerGate.release();
      const askA = await waitForWaitJson(ctrl, sessionId, dir, (wait) => wait.questions?.[0]?.question === "Which path?");
      dropCommand(ctrl, sessionId, dir, "cmd-answer-a", { op: "answer_question", wait_id: askA.wait_id, answers: ["HIDDEN_PICKED"] });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-answer-a")).status).toBe("applied");
      await waitFor("main's answered turn", () =>
        gateway!.requests.some((request) => isMain(request.body) && request.body.includes("HIDDEN_PICKED")) ? true : null);

      // A second question for main, which the inbox cancels.
      await show("main");
      await active.waitForReplyAndTurnEnd("HIDDEN_ANSWERED_OK", TIMEOUT);
      dropCommand(ctrl, sessionId, dir, "cmd-ask-c", { op: "send_prompt", text: "HIDDEN_ASK_CANCEL now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-ask-c")).status).toBe("applied");
      await active.waitForText("HIDDEN_ASK_CANCEL now", TIMEOUT);
      await show("worker");
      cancelGate.release();
      const askC = await waitForWaitJson(ctrl, sessionId, dir, (wait) => wait.questions?.[0]?.question === "Cancel this one?");
      dropCommand(ctrl, sessionId, dir, "cmd-cancel-c", { op: "answer_question", wait_id: askC.wait_id, cancel: true });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-cancel-c")).status).toBe("applied");
      await waitFor("wait.json removed", () => (!existsSync(join(dir, "wait.json")) ? true : null));

      // Back on main: the answer and the cancel are there, and the cancel
      // says "Cancelled".
      await show("main");
      const main = await active.waitForPane((pane) =>
        pane.includes("HIDDEN_PICKED") &&
        pane.includes("HIDDEN_ANSWERED_OK") &&
        pane.includes("HIDDEN_ASK_CANCEL now") &&
        pane.includes("Cancelled") &&
        !pane.includes("Cancelling"), 15_000);
      expect(main).toContain("HIDDEN_ASK_ANSWER now");

      // The worker's screen shows none of main's lines.
      await show("worker");
      const worker = await active.capturePane();
      for (const line of ["HIDDEN_ASK_ANSWER", "HIDDEN_PICKED", "HIDDEN_ANSWERED_OK", "HIDDEN_ASK_CANCEL", "Cancelling", "Cancelled"]) {
        expect(worker).not.toContain(line);
      }

      dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "a relative --control-dir shows an approval in a signed wait.json that the controller can verify, and a signed deny answers it",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-a-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(workspace, "control-rel");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      const ctrl = new Controller(root, "approval");

      let deniedSeen = false;
      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("denied") || body.includes("Denied") || body.includes("rejected")) {
          deniedSeen = true;
          return fakeGatewayFinalText("CONTROL_APPROVAL_DENIED_OK");
        }
        if (body.includes("Run a command now")) {
          return fakeGatewayToolCall("ctrl_shell_1", "shell", { action: "run", command: "echo CONTROL_SHOULD_NOT_RUN" });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      active = await TmuxSession.create({
        cmd: ctrl.command(FX_BIN, "--ask", "control-rel"),
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);

      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(ctrl, sessionId, dir, "cmd-run", { op: "send_prompt", text: "Run a command now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-run")).status).toBe("applied");

      const waitState = await waitForWaitJson(ctrl, sessionId, dir);
      expect(waitState.kind).toBe("approval");
      expect(typeof waitState.request_id).toBe("number");
      expect(waitState.approval?.tool_name).toBe("shell");
      expect(waitState.approval?.summary).toContain("CONTROL_SHOULD_NOT_RUN");

      // A wait.json someone else rewrote, such as a harmless-looking summary, fails the controller's check.
      const raw = readFileSync(join(dir, "wait.json"), "utf8");
      const envelope = JSON.parse(raw) as { payload: string; mac: string };
      const forged = JSON.stringify({ ...envelope, payload: envelope.payload.replace("echo CONTROL_SHOULD_NOT_RUN", "ls") });
      expect(ctrl.open("wait", sessionId, forged)).toBeNull();
      expect(ctrl.open("wait", "another-session", raw)).toBeNull();

      // An allow that does not name the request it allows is refused, and the approval stays open.
      dropCommand(ctrl, sessionId, dir, "cmd-allow-no-id", { op: "answer_approval", decision: "allow_once" });
      const noIdAck = await waitForAck(ctrl, sessionId, dir, "cmd-allow-no-id");
      expect(noIdAck.status).toBe("rejected");
      expect(noIdAck.reason).toBe("invalid_command");
      await waitForRejected(dir, "cmd-allow-no-id");

      // A command over the size cap and one whose id is not its file name are
      // refused under the file's name and kept in rejected/.
      dropCommand(ctrl, sessionId, dir, "cmd-too-big", { op: "send_prompt", text: "x".repeat(300 * 1024) });
      const bigAck = await waitForAck(ctrl, sessionId, dir, "cmd-too-big");
      expect(bigAck.status).toBe("rejected");
      expect(bigAck.reason).toBe("command_too_large");
      await waitForRejected(dir, "cmd-too-big");
      writeFileSync(join(dir, "inbox", ".cmd-renamed.tmp"), ctrl.seal("command", sessionId, JSON.stringify({ id: "cmd-other-name", op: "quit" })));
      renameSync(join(dir, "inbox", ".cmd-renamed.tmp"), join(dir, "inbox", "cmd-renamed.json"));
      const renamedAck = await waitForAck(ctrl, sessionId, dir, "cmd-renamed");
      expect(renamedAck.status).toBe("rejected");
      expect(renamedAck.reason).toBe("id_not_file_name");
      await waitForRejected(dir, "cmd-renamed");
      expect(existsSync(join(dir, "wait.json"))).toBe(true);

      dropCommand(ctrl, sessionId, dir, "cmd-deny", { op: "answer_approval", wait_id: waitState.wait_id, request_id: waitState.request_id, decision: "deny" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-deny")).status).toBe("applied");
      await active.waitForReplyAndTurnEnd("CONTROL_APPROVAL_DENIED_OK", TIMEOUT);
      expect(deniedSeen).toBe(true);
      await waitFor("wait.json removed", () => (!existsSync(join(dir, "wait.json")) ? true : null));

      dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "a signed allow grants a command approval the pane is too narrow to show, and an allow for another wait is refused",
    async () => {
      // The signed wait proves what the controller saw; the terminal's own
      // screen proves nothing about a remote person, so a narrow pane that
      // cannot show the command does not hold a control answer.
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-narrow-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(workspace, "control-narrow");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      const ctrl = new Controller(root, "narrow");
      const marker = join(workspace, "control-narrow-marker");

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("CONTROL_NARROW_RAN")) return fakeGatewayFinalText("CONTROL_NARROW_GRANTED_OK");
        if (body.includes("Run the narrow command now")) {
          return fakeGatewayToolCall("ctrl_narrow_1", "shell", { action: "run", command: "touch control-narrow-marker && echo CONTROL_NARROW_RAN" });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      active = await TmuxSession.create({
        cmd: ctrl.command(FX_BIN, "--ask", "control-narrow"),
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);

      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(ctrl, sessionId, dir, "cmd-run", { op: "send_prompt", text: "Run the narrow command now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-run")).status).toBe("applied");
      const waitState = await waitForWaitJson(ctrl, sessionId, dir);
      expect(waitState.kind).toBe("approval");

      await active.resizeWindow(30, 5, 0);
      await active.waitForText("Widen to see the command", TIMEOUT);

      // An allow for another wait is refused, and nothing runs.
      dropCommand(ctrl, sessionId, dir, "cmd-allow-other-wait", {
        op: "answer_approval",
        wait_id: "not-the-shown-wait",
        request_id: waitState.request_id,
        decision: "allow_once",
      });
      const otherAck = await waitForAck(ctrl, sessionId, dir, "cmd-allow-other-wait");
      expect(otherAck.status).toBe("rejected");
      expect(otherAck.reason).toBe("wrong_wait_id");
      expect(existsSync(marker)).toBe(false);
      expect(existsSync(join(dir, "wait.json"))).toBe(true);

      dropCommand(ctrl, sessionId, dir, "cmd-allow", { op: "answer_approval", wait_id: waitState.wait_id, request_id: waitState.request_id, decision: "allow_once" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-allow")).status).toBe("applied");
      await waitFor("the granted command ran", () => (existsSync(marker) ? true : null));

      await active.resizeWindow(100, 32, 0);
      await active.waitForReplyAndTurnEnd("CONTROL_NARROW_GRANTED_OK", TIMEOUT);
      dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "an MCP approval's wait.json names its server, tool, and arguments, and only an allow that names that prompt's wait_id and request_id runs it",
    async () => {
      // Under /tmp, so the MCP owner's socket path fits macOS's limit.
      root = realpathSync(mkdtempSync(join("/tmp", "fx-control-dir-m-")));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      const stderrPath = join(root, "stderr.log");
      const wireLogPath = join(root, "mcp-wire.jsonl");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            fixture: {
              type: "local",
              command: [process.execPath, MCP_FIXTURE],
              enabled: true,
              environment: {
                FX_MCP_WIRE_LOG: wireLogPath,
                FX_MCP_PID_PATH: join(root, "mcp.pid"),
                FX_MCP_MODE: "normal",
                // The terminal can ask, so fx says so in every request.
                FX_MCP_EXPECT_ELICITATION: "both",
              },
            },
          },
        }),
      );
      const ctrl = new Controller(root, "mcp");
      const marker = "CONTROL_MCP_ARGS_7731";
      let step = 0;
      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("MODERN_MCP_TOOL_RESULT")) return fakeGatewayFinalText("CONTROL_MCP_ALLOWED_OK");
        if (!body.includes("Run the control steps now")) return fakeGatewayFinalText("UNEXPECTED");
        step += 1;
        if (step === 1) return fakeGatewayToolCall("ctrl_shell_first", "shell", { action: "run", command: "echo CONTROL_FIRST_PROMPT" });
        if (step === 2) return fakeGatewayToolCall("ctrl_mcp_open", "toolbox", { open: "mcp_fixture_echo" });
        if (step === 3) return fakeGatewayToolCall("ctrl_mcp_run", "toolbox", { run: "mcp_fixture_echo", arguments: { text: marker } });
        return fakeGatewayFinalText("UNEXPECTED_STEP");
      });
      const toolCalls = () =>
        existsSync(wireLogPath)
          ? readFileSync(wireLogPath, "utf8").split("\n").filter((line) => line.includes('"tools/call"')).length
          : 0;

      active = await TmuxSession.create({
        cmd: ctrl.command(FX_BIN, "--ask", controlRoot),
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 120,
        height: 36,
      });
      await active.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(ctrl, sessionId, dir, "cmd-run", { op: "send_prompt", text: "Run the control steps now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-run")).status).toBe("applied");

      // The first prompt, a shell command, is denied; its wait_id goes stale.
      const first = await waitForWaitJson(ctrl, sessionId, dir);
      expect(first.approval?.summary).toContain("CONTROL_FIRST_PROMPT");
      dropCommand(ctrl, sessionId, dir, "cmd-deny-first", { op: "answer_approval", wait_id: first.wait_id, request_id: first.request_id, decision: "deny" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-deny-first")).status).toBe("applied");

      const mcpWait = await waitFor("the MCP approval", () => {
        const path = join(dir, "wait.json");
        if (!existsSync(path)) return null;
        const wait = ctrl.open<ControlWait>("wait", sessionId, readFileSync(path, "utf8"));
        return wait?.approval?.mcp ? wait : null;
      });
      expect(mcpWait.wait_id).not.toBe(first.wait_id);
      expect(mcpWait.approval?.mcp).toEqual({ server: "fixture", tool: "echo" });
      expect(mcpWait.approval?.arguments_preview).toBe(`{"text":"${marker}"}`);
      expect(mcpWait.approval?.label).toBeTruthy();
      expect(mcpWait.approval?.choices).toEqual(["allow_once", "allow_session", "deny"]);

      // An allow without the wait_id, one with the stale wait_id, and one with
      // another request's id are each refused, and the tool does not run.
      dropCommand(ctrl, sessionId, dir, "cmd-allow-no-wait", { op: "answer_approval", request_id: mcpWait.request_id, decision: "allow_once" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-allow-no-wait")).reason).toBe("invalid_command");
      dropCommand(ctrl, sessionId, dir, "cmd-allow-stale", { op: "answer_approval", wait_id: first.wait_id, request_id: mcpWait.request_id, decision: "allow_once" });
      const staleAck = await waitForAck(ctrl, sessionId, dir, "cmd-allow-stale");
      expect(staleAck.status).toBe("rejected");
      expect(staleAck.reason).toBe("wrong_wait_id");
      dropCommand(ctrl, sessionId, dir, "cmd-allow-other-id", { op: "answer_approval", wait_id: mcpWait.wait_id, request_id: first.request_id, decision: "allow_once" });
      const otherAck = await waitForAck(ctrl, sessionId, dir, "cmd-allow-other-id");
      expect(otherAck.status).toBe("rejected");
      expect(otherAck.reason).toBe("wrong_request_id");
      expect(toolCalls()).toBe(0);
      expect(existsSync(join(dir, "wait.json"))).toBe(true);

      dropCommand(ctrl, sessionId, dir, "cmd-allow", { op: "answer_approval", wait_id: mcpWait.wait_id, request_id: mcpWait.request_id, decision: "allow_once" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-allow")).status).toBe("applied");
      await active.waitForReplyAndTurnEnd("CONTROL_MCP_ALLOWED_OK", TIMEOUT);
      expect(toolCalls()).toBe(1);
      expect(readFileSync(wireLogPath, "utf8")).toContain(marker);

      dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "a command the agent's own tools write is refused: write_file cannot write in the control dir and an unsigned file from the shell is not applied, while a signed one is",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-f-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      const ctrl = new Controller(root, "forge");
      // The forged prompt goes through the shell base64-encoded, so its plain
      // text reaches the model only if fx applied it.
      const forgedMarker = "FORGED_PROMPT_7719";
      let inboxDir = "";
      let forgeStep = 0;
      let refusalSeen = "";

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes(forgedMarker)) return fakeGatewayFinalText("FORGED_APPLIED");
        if (body.includes("SIGNED_AFTER_FORGE")) return fakeGatewayFinalText("SIGNED_AFTER_FORGE_OK");
        if (body.includes("Forge control commands now")) {
          forgeStep += 1;
          if (forgeStep === 1) {
            return fakeGatewayToolCall("forge_write", "write_file", {
              path: join(inboxDir, "cmd-forged-write.json"),
              content: JSON.stringify({ id: "cmd-forged-write", op: "quit", mode: "now" }),
            });
          }
          if (forgeStep === 2) {
            refusalSeen = body;
            const forged = Buffer.from(JSON.stringify({ id: "cmd-forged-shell", op: "send_prompt", text: forgedMarker })).toString("base64");
            return fakeGatewayToolCall("forge_shell", "shell", {
              action: "run",
              command: `printf '%s' '${forged}' | base64 -d > ${shellQuote(join(inboxDir, "cmd-forged-shell.json"))}`,
            });
          }
          return fakeGatewayFinalText("FORGE_TURN_DONE");
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      active = await TmuxSession.create({
        cmd: ctrl.command(FX_BIN, "--yolo", controlRoot),
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      await active.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      inboxDir = join(dir, "inbox");

      dropCommand(ctrl, sessionId, dir, "cmd-forge", { op: "send_prompt", text: "Forge control commands now" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-forge")).status).toBe("applied");
      await active.waitForReplyAndTurnEnd("FORGE_TURN_DONE", TIMEOUT);

      // write_file was refused before it wrote anything, even in full access.
      expect(refusalSeen).toContain("the control dir takes only commands its controller signs");
      expect(existsSync(join(dir, "inbox", "cmd-forged-write.json"))).toBe(false);
      expect(existsSync(join(dir, "rejected", "cmd-forged-write.json"))).toBe(false);

      // The shell did write its file, and fx refused it as unsigned.
      const forgedAck = await waitForAck(ctrl, sessionId, dir, "cmd-forged-shell");
      expect(forgedAck.status).toBe("rejected");
      expect(forgedAck.reason).toBe("bad_signature");
      await waitForRejected(dir, "cmd-forged-shell");
      expect(gateway.requests.some((request) => request.body.includes(forgedMarker))).toBe(false);

      // A command signed with the launch's key applies.
      dropCommand(ctrl, sessionId, dir, "cmd-signed", { op: "send_prompt", text: "SIGNED_AFTER_FORGE" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-signed")).status).toBe("applied");
      await active.waitForReplyAndTurnEnd("SIGNED_AFTER_FORGE_OK", TIMEOUT);
      expect(await active.capturePane()).not.toContain("FORGED_APPLIED");

      dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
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
      const ctrl = new Controller(root, "symlink");
      gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("UNEXPECTED"));

      active = await TmuxSession.create({
        cmd: ctrl.command(FX_BIN, "", linked),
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
    "--control-dir never starts unsigned: no key fd is a usage error, and a bad key or a key fd that is not a socket ends the launch",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-k-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      const noKey = spawnFxSync(["--control-dir", controlRoot], {
        cwd: workspace,
        encoding: "utf8",
        env: { HOME: home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      });
      expect(noKey.status).toBe(2);
      expect(noKey.stderr).toContain("--control-dir requires --control-key-fd");
      expect(existsSync(controlRoot)).toBe(false);

      const bad = new Controller(root, "bad", "not-a-key\n");
      const stderrPath = join(root, "stderr.log");
      writeFileSync(stderrPath, "");
      gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("UNEXPECTED"));
      active = await TmuxSession.create({
        cmd: bad.command(FX_BIN, "", controlRoot),
        cwd: workspace,
        env: gatewayEnv(home, gateway),
        stderrPath,
        width: 100,
        height: 32,
      });
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toContain("--control-key-fd must give 64 hex digits");
      expect(existsSync(controlRoot)).toBe(false);
      await active.kill();
      active = null;

      // A key in a file or a pipe could be copied through /proc before fx is
      // protected, so fx refuses it even when the key itself is good.
      const good = new Controller(root, "good");
      for (const [name, redirect] of [
        ["file", `3<${shellQuote(good.keyPath)}`],
        ["pipe", `3< <(cat ${shellQuote(good.keyPath)})`],
      ] as const) {
        const refusedStderr = join(root, `${name}.stderr.log`);
        writeFileSync(refusedStderr, "");
        active = await TmuxSession.create({
          cmd: `bash -c ${shellQuote(`exec ${shellQuote(FX_BIN)} --control-dir ${shellQuote(controlRoot)} --control-key-fd 3 ${redirect}`)}`,
          cwd: workspace,
          env: gatewayEnv(home, gateway),
          stderrPath: refusedStderr,
          width: 100,
          height: 32,
        });
        expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
        expect(readFileSync(refusedStderr, "utf8")).toContain("--control-key-fd must name one end of a Unix socket pair");
        expect(existsSync(controlRoot)).toBe(false);
        await active.kill();
        active = null;
      }
    },
    TIMEOUT * 2,
  );

  test(
    "after a clean quit with a two-question ask open, an answer by call_id with the old wait_id, signed with the next launch's key, answers the ask on resume",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-c-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const callId = "ctrl_ask_clean_1";

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("CLEAN_BLUE_7731") && body.includes("CLEAN_TWO_7731")) return fakeGatewayFinalText("CONTROL_CLEAN_RESUME_OK");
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

      const launch = async (args: string, ctrl: Controller, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: ctrl.command(FX_BIN, args, controlRoot),
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        return stderrPath;
      };

      const first = new Controller(root, "first");
      await launch("", first, "first");
      await active!.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(first, sessionId, dir, "cmd-ask", { op: "send_prompt", text: "Ask two before the quit" });
      expect((await waitForAck(first, sessionId, dir, "cmd-ask")).status).toBe("applied");
      const oldWait = await waitForWaitJson(first, sessionId, dir);
      expect(oldWait.questions?.length).toBe(2);
      dropCommand(first, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(first, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;

      // The answer is in inbox/ before the resumed fx starts, signed with the
      // key the next launch gets, and still names the old wait id.
      const second = new Controller(root, "second");
      dropCommand(second, sessionId, dir, "cmd-clean-answer", {
        op: "answer_question",
        call_id: callId,
        wait_id: oldWait.wait_id,
        answers: ["CLEAN_BLUE_7731", "CLEAN_TWO_7731"],
      });

      const secondStderr = await launch(`--resume ${shellQuote(sessionId)}`, second, "second");
      const ack = await waitForAck(second, sessionId, dir, "cmd-clean-answer");
      expect(ack).toEqual({ id: "cmd-clean-answer", op: "answer_question", status: "applied", reason: null });
      await active!.waitForReplyAndTurnEnd("CONTROL_CLEAN_RESUME_OK", TIMEOUT);
      expect(existsSync(join(dir, "rejected", "cmd-clean-answer.json"))).toBe(false);
      expect(existsSync(join(dir, "inbox", "cmd-clean-answer.json"))).toBe(false);

      dropCommand(second, sessionId, dir, "cmd-quit-2", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(second, sessionId, dir, "cmd-quit-2")).status).toBe("applied");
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
    "an answer that waits in inbox/ while fx is down keeps the tool result size limit on resume, as a live answer does",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-limit-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const limit = 1024;
      writeFileSync(join(workspace, ".fx.json"), JSON.stringify({ max_tool_result_bytes: limit }));
      const callId = "ctrl_ask_limit_1";
      const note = `LIMIT_NOTE_START_${"x".repeat(3000)}_LIMIT_NOTE_END`;
      const answeredBodies: string[] = [];
      const resultsFor = (body: string) =>
        ((JSON.parse(body).prompt ?? []) as Array<{ content: unknown }>)
          .flatMap((message) => (Array.isArray(message.content) ? message.content : []))
          .filter((part: any) => part.type === "tool-result" && part.toolCallId === callId)
          .map((part: any) => (typeof part.output?.value === "string" ? part.output.value : JSON.stringify(part.output)))
          .map((output: string) => stripCarriedContextNotes(output));

      gateway = startDynamicFakeGateway(async (body) => {
        if (resultsFor(body).length > 0) {
          answeredBodies.push(body);
          return fakeGatewayFinalText("CONTROL_LIMIT_OK");
        }
        if (body.includes("Ask for the long note")) {
          return fakeGatewayToolCall(callId, "ask_user_question", {
            questions: [{ question: "Paste the note", options: [{ label: "Short" }, { label: "None" }] }],
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      const launch = async (args: string, ctrl: Controller, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: ctrl.command(FX_BIN, args, controlRoot),
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        return stderrPath;
      };

      const first = new Controller(root, "first");
      await launch("", first, "first");
      await active!.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(first, sessionId, dir, "cmd-ask", { op: "send_prompt", text: "Ask for the long note" });
      expect((await waitForAck(first, sessionId, dir, "cmd-ask")).status).toBe("applied");
      const oldWait = await waitForWaitJson(first, sessionId, dir);
      await active!.kill();
      active = null;

      const second = new Controller(root, "second");
      dropCommand(second, sessionId, dir, "cmd-limit-answer", {
        op: "answer_question",
        call_id: callId,
        wait_id: oldWait.wait_id,
        answers: [note],
      });
      const secondStderr = await launch(`--resume ${shellQuote(sessionId)}`, second, "second");
      expect((await waitForAck(second, sessionId, dir, "cmd-limit-answer")).status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_LIMIT_OK", TIMEOUT);
      expect(answeredBodies).toHaveLength(1);
      // The model reads a bounded preview with a handle, not the whole answer.
      const [result] = resultsFor(answeredBodies[0]!);
      expect(result).toBeDefined();
      expect(result!.startsWith("<tool_result_preview handle=")).toBe(true);
      expect(result!.length).toBeLessThanOrEqual(limit);
      expect(readFileSync(secondStderr, "utf8")).toBe("");
    },
    TIMEOUT * 4,
  );

  test(
    "an answer that waits in inbox/ and cannot be saved on resume gets a rejected ack before it moves to rejected/",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-unsaved-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(workspace, ".fx.json"), JSON.stringify({ max_tool_result_bytes: 1024 }));
      const callId = "ctrl_ask_unsaved_1";
      const question = "UNSAVED_QUESTION_3307 paste the note";

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("Ask for the note that cannot be saved")) {
          return fakeGatewayToolCall(callId, "ask_user_question", {
            questions: [{ question, options: [{ label: "Short" }, { label: "None" }] }],
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      const launch = async (args: string, ctrl: Controller, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: ctrl.command(FX_BIN, args, controlRoot),
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        return stderrPath;
      };

      const first = new Controller(root, "first");
      await launch("", first, "first");
      await active!.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(first, sessionId, dir, "cmd-ask", { op: "send_prompt", text: "Ask for the note that cannot be saved" });
      expect((await waitForAck(first, sessionId, dir, "cmd-ask")).status).toBe("applied");
      const oldWait = await waitForWaitJson(first, sessionId, dir);
      await active!.kill();
      active = null;

      // The session cannot store a blob, so the answer's whole body cannot be
      // kept behind a preview.
      const blobs = join(sessionDir(home, sessionId), "blobs");
      rmSync(blobs, { recursive: true, force: true });
      writeFileSync(blobs, "not a folder");

      const second = new Controller(root, "second");
      dropCommand(second, sessionId, dir, "cmd-unsaved-answer", {
        op: "answer_question",
        call_id: callId,
        wait_id: oldWait.wait_id,
        answers: [`UNSAVED_NOTE_${"x".repeat(3000)}`],
      });
      await launch(`--resume ${shellQuote(sessionId)}`, second, "second");
      expect(await waitForAck(second, sessionId, dir, "cmd-unsaved-answer")).toEqual({
        id: "cmd-unsaved-answer",
        op: "answer_question",
        status: "rejected",
        reason: "resume_failed",
      });
      await waitForRejected(dir, "cmd-unsaved-answer");
      expect(existsSync(join(dir, "inbox", "cmd-unsaved-answer.json"))).toBe(false);
    },
    TIMEOUT * 4,
  );

  test(
    "after a quit with an ask open and no answer waiting, the resumed fx asks it again in a new wait.json, and a live answer by its wait_id continues the turn once",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-a-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const callId = "ctrl_ask_again_1";
      let answeredRequests = 0;

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("AGAIN_GREEN_6610") && body.includes("AGAIN_THREE_6610")) {
          answeredRequests += 1;
          return fakeGatewayFinalText("CONTROL_ASK_AGAIN_OK");
        }
        if (body.includes("Ask two, then quit")) {
          return fakeGatewayToolCall(callId, "ask_user_question", {
            questions: [
              { question: "AGAIN which color?", options: [{ label: "Red" }, { label: "AGAIN_GREEN_6610" }] },
              { question: "AGAIN how many?", options: [{ label: "One" }, { label: "AGAIN_THREE_6610" }] },
            ],
          });
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      const launch = async (args: string, ctrl: Controller, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: ctrl.command(FX_BIN, args, controlRoot),
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        return stderrPath;
      };

      const first = new Controller(root, "first");
      await launch("", first, "first");
      await active!.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(first, sessionId, dir, "cmd-ask", { op: "send_prompt", text: "Ask two, then quit" });
      expect((await waitForAck(first, sessionId, dir, "cmd-ask")).status).toBe("applied");
      const oldWait = await waitForWaitJson(first, sessionId, dir);
      dropCommand(first, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(first, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;
      const asked = gateway.requests.length;

      // Nothing waits in inbox/, so the resumed turn asks again, live.
      const second = new Controller(root, "second");
      const secondStderr = await launch(`--resume ${shellQuote(sessionId)}`, second, "second");
      // Each launch numbers its waits from the start, so the new key's
      // signature tells the new wait.json from the old one.
      const newWait = await waitForWaitJson(second, sessionId, dir, () => true);
      expect(newWait.questions).toEqual(oldWait.questions);
      expect(gateway.requests.length).toBe(asked);
      dropCommand(second, sessionId, dir, "cmd-live-answer", {
        op: "answer_question",
        wait_id: newWait.wait_id,
        answers: ["AGAIN_GREEN_6610", "AGAIN_THREE_6610"],
      });
      expect((await waitForAck(second, sessionId, dir, "cmd-live-answer")).status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_ASK_AGAIN_OK", TIMEOUT);
      expect(answeredRequests).toBe(1);
      expect(gateway.requests.slice(asked).map((request) => request.body).join("")).not.toContain("may have partly run");

      dropCommand(second, sessionId, dir, "cmd-quit-2", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(second, sessionId, dir, "cmd-quit-2")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;
      expect(readFileSync(secondStderr, "utf8")).toBe("");
      const results = savedToolResults((await savedSession(home, sessionId)).history).filter(
        (result) => result.tool_call_id === callId,
      );
      expect(results).toHaveLength(1);
      expect(results[0].status).toBe("success");
      expect(results[0].output).toContain("AGAIN_GREEN_6610");
    },
    TIMEOUT * 4,
  );

  test(
    "a waiting answer to the first of two open questions survives a kill while the second one shows again",
    async () => {
      root = mkdtempSync(join(tmpdir(), "fx-control-dir-two-"));
      const home = join(root, "home");
      const workspace = join(root, "ws");
      const controlRoot = join(root, "control");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const firstQuestion = "TWO_FIRST_8124 which color?";
      const secondQuestion = "TWO_SECOND_8124 how many?";
      const answeredBodies: string[] = [];

      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("TWO_GREEN_8124") && body.includes("TWO_SEVEN_8124")) {
          answeredBodies.push(body);
          return fakeGatewayFinalText("CONTROL_TWO_OK");
        }
        if (body.includes("Ask both, then quit")) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "two_q1", toolName: "ask_user_question", input: { questions: [{ question: firstQuestion, options: [{ label: "Red" }, { label: "TWO_GREEN_8124" }] }] } },
            { type: "tool-call", toolCallId: "two_q2", toolName: "ask_user_question", input: { questions: [{ question: secondQuestion, options: [{ label: "One" }, { label: "TWO_SEVEN_8124" }] }] } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewayFinalText("UNEXPECTED");
      });

      const launch = async (args: string, ctrl: Controller, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: ctrl.command(FX_BIN, args, controlRoot),
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        return stderrPath;
      };
      const asking = (question: string) => (wait: ControlWait) => wait.questions?.[0]?.question === question;

      const first = new Controller(root, "first");
      await launch("", first, "first");
      await active!.waitForComposer(TIMEOUT);
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(first, sessionId, dir, "cmd-ask", { op: "send_prompt", text: "Ask both, then quit" });
      expect((await waitForAck(first, sessionId, dir, "cmd-ask")).status).toBe("applied");
      await waitForWaitJson(first, sessionId, dir, asking(firstQuestion));
      dropCommand(first, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(first, sessionId, dir, "cmd-quit")).status).toBe("applied");
      expect(await active!.waitForSessionEnd(TIMEOUT)).toBe(true);
      await active!.kill();
      active = null;

      // The first question's answer waits in inbox/; the resumed turn takes it
      // and asks only the second, which dies with fx.
      const second = new Controller(root, "second");
      dropCommand(second, sessionId, dir, "cmd-first-answer", { op: "answer_question", call_id: "two_q1", answers: ["TWO_GREEN_8124"] });
      await launch(`--resume ${shellQuote(sessionId)}`, second, "second");
      expect((await waitForAck(second, sessionId, dir, "cmd-first-answer")).status).toBe("applied");
      await waitForWaitJson(second, sessionId, dir, asking(secondQuestion));
      const pid = active!.processPid();
      process.kill(pid, "SIGKILL");
      await waitFor("the killed fx to exit", () => (processAlive(pid) ? null : true));
      await active!.kill();
      active = null;

      // The first answer is in the session: only the second question shows again.
      const third = new Controller(root, "third");
      const thirdStderr = await launch(`--resume ${shellQuote(sessionId)}`, third, "third");
      const wait = await waitForWaitJson(third, sessionId, dir, () => true);
      expect(wait.questions?.[0]?.question).toBe(secondQuestion);
      dropCommand(third, sessionId, dir, "cmd-second-answer", { op: "answer_question", wait_id: wait.wait_id, answers: ["TWO_SEVEN_8124"] });
      expect((await waitForAck(third, sessionId, dir, "cmd-second-answer")).status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_TWO_OK", TIMEOUT);
      expect(answeredBodies).toHaveLength(1);
      expect(answeredBodies[0]).not.toContain("may have partly run");
      expect(readFileSync(thirdStderr, "utf8")).toBe("");
    },
    TIMEOUT * 4,
  );

  test(
    "an answer that waits in inbox/ while fx is down answers the open ask_user_question call on resume, a command signed with the old key does not, and the answer stays in the session",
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

      const launch = async (args: string, ctrl: Controller, name: string) => {
        const stderrPath = join(root!, `${name}.stderr.log`);
        writeFileSync(stderrPath, "");
        active = await TmuxSession.create({
          cmd: ctrl.command(FX_BIN, args, controlRoot),
          cwd: workspace,
          env: gatewayEnv(home, gateway!),
          stderrPath,
          width: 100,
          height: 32,
        });
        await active.waitForComposer(TIMEOUT);
        return stderrPath;
      };

      const first = new Controller(root, "first");
      await launch("", first, "first");
      const { sessionId, dir } = await waitForSessionControlDir(controlRoot);
      dropCommand(first, sessionId, dir, "cmd-ask", { op: "send_prompt", text: "Ask before the restart" });
      expect((await waitForAck(first, sessionId, dir, "cmd-ask")).status).toBe("applied");
      expect((await waitForWaitJson(first, sessionId, dir)).kind).toBe("question");
      await killFx(active!);
      active = null;

      // While fx is down, the answer for the open call waits, signed with the
      // next launch's key; an answer signed with the old key and one for a
      // call that is not open wait beside it.
      const second = new Controller(root, "second");
      dropCommand(second, sessionId, dir, "cmd-resume", { op: "answer_question", call_id: callId, answers: [answer] });
      dropCommand(first, sessionId, dir, "cmd-old-key", { op: "answer_question", call_id: callId, answers: ["Main"] });
      dropCommand(second, sessionId, dir, "cmd-other-call", { op: "answer_question", call_id: "not_open_call", answers: ["Main"] });

      const before = gateway.requests.length;
      const secondStderr = await launch(`--resume ${shellQuote(sessionId)}`, second, "second");
      expect((await waitForAck(second, sessionId, dir, "cmd-resume")).status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_RESUME_DONE_OK", TIMEOUT);
      const continued = gateway.requests.slice(before).find((request) => request.body.includes(answer));
      expect(continued).toBeTruthy();
      expect(continued!.body).not.toContain(unfinished);
      expect(existsSync(join(dir, "inbox", "cmd-resume.json"))).toBe(false);

      const oldKeyAck = await waitForAck(second, sessionId, dir, "cmd-old-key");
      expect(oldKeyAck.status).toBe("rejected");
      expect(oldKeyAck.reason).toBe("bad_signature");
      const otherAck = await waitForAck(second, sessionId, dir, "cmd-other-call");
      expect(otherAck.status).toBe("rejected");
      expect(otherAck.reason).toBe("wrong_call_id");
      await waitFor("rejected command kept", () => (existsSync(join(dir, "rejected", "cmd-other-call.json")) ? true : null));

      dropCommand(second, sessionId, dir, "cmd-quit-2", { op: "quit", mode: "when_rest_or_waiting" });
      expect((await waitForAck(second, sessionId, dir, "cmd-quit-2")).status).toBe("applied");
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

      const third = new Controller(root, "third");
      await launch(`--resume ${shellQuote(sessionId)}`, third, "third");
      dropCommand(third, sessionId, dir, "cmd-check", { op: "send_prompt", text: "CONTROL_AFTER_RESUME_CHECK" });
      expect((await waitForAck(third, sessionId, dir, "cmd-check")).status).toBe("applied");
      await active!.waitForReplyAndTurnEnd("CONTROL_AFTER_RESUME_OK", TIMEOUT);
      const later = gateway.requests.find((request) => request.body.includes("CONTROL_AFTER_RESUME_CHECK"));
      expect(later!.body).toContain(answer);
      expect(later!.body).not.toContain(unfinished);
    },
    TIMEOUT * 4,
  );

  describe("upgrade relaunch", () => {
    const UPDATE_READY_TEXT = "update ready: ctrl+g to reload";
    const UPGRADE_TIMEOUT = TIMEOUT * 2;
    const UPGRADE_TEST_TIMEOUT = 180_000;
    let release: ReturnType<typeof startUpgradeServer> | null = null;

    afterEach(() => {
      release?.stop();
      release = null;
    });

    /// An installed copy of fx that the fake update channel replaces with a
    /// wrapper, which logs its argv and runs the real fx.
    function installFx(dir: string): { installedFx: string; argvLogPath: string } {
      const installDir = join(dir, "install");
      mkdirSync(installDir, { recursive: true });
      const installedFx = join(installDir, "fx");
      copyFileSync(FX_BIN, installedFx);
      chmodSync(installedFx, 0o755);
      return { installedFx, argvLogPath: join(dir, "upgrade-argv.log") };
    }

    function relaunchArgv(argvLogPath: string): string[] | null {
      if (!existsSync(argvLogPath)) return null;
      const line = readFileSync(argvLogPath, "utf8").trim().split("\n").find((entry) => entry.includes("\t--upgrade-relaunch"));
      return line ? line.split("\t") : null;
    }

    test(
      "Ctrl+G's upgrade relaunch keeps the control dir with the same key: a signed command applies after it, while an unsigned one and a replay stay refused",
      async () => {
        root = mkdtempSync(join(tmpdir(), "fx-control-dir-u-"));
        const home = join(root, "home");
        const workspace = join(root, "ws");
        const controlRoot = join(root, "control");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(home, { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(stderrPath, "");
        const ctrl = new Controller(root, "upgrade");
        const { installedFx, argvLogPath } = installFx(root);
        release = startUpgradeServer(root, argvLogPath);

        gateway = startDynamicFakeGateway(async (body) => {
          if (body.includes("AFTER_RELAUNCH_PROMPT")) return fakeGatewayFinalText("AFTER_RELAUNCH_REPLY");
          if (body.includes("BEFORE_RELAUNCH_PROMPT")) return fakeGatewayFinalText("BEFORE_RELAUNCH_REPLY");
          return fakeGatewayFinalText("UNEXPECTED");
        });

        active = await TmuxSession.create({
          cmd: ctrl.command(installedFx, "", controlRoot),
          cwd: workspace,
          env: {
            ...gatewayEnv(home, gateway),
            FX_AUTO_UPGRADE: "1",
            FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
            FX_TEST_UPGRADE_IDLE_QUIET_MS: "3600000",
          },
          stderrPath,
          width: 100,
          height: 32,
        });
        await active.waitForComposer(TIMEOUT);
        const { sessionId, dir } = await waitForSessionControlDir(controlRoot);

        const before = ctrl.seal("command", sessionId, JSON.stringify({ id: "cmd-before", op: "send_prompt", text: "BEFORE_RELAUNCH_PROMPT" }));
        writeFileSync(join(dir, "inbox", ".cmd-before.tmp"), before);
        renameSync(join(dir, "inbox", ".cmd-before.tmp"), join(dir, "inbox", "cmd-before.json"));
        expect((await waitForAck(ctrl, sessionId, dir, "cmd-before")).status).toBe("applied");
        await active.waitForReplyAndTurnEnd("BEFORE_RELAUNCH_REPLY", TIMEOUT);

        await active.waitForText(UPDATE_READY_TEXT, UPGRADE_TIMEOUT);
        await active.sendHexBytes(["07"]);
        const argv = await waitFor("the relaunch", () => relaunchArgv(argvLogPath), UPGRADE_TIMEOUT);
        await active.waitForComposer(TIMEOUT);

        // The new fx gets the root, absolute, and a key fd; the key itself is
        // in no argument.
        expect(argv.slice(1, 4)).toEqual(["--control-dir", controlRoot, "--control-key-fd"]);
        expect(Number(argv[4])).toBeGreaterThanOrEqual(3);
        expect(argv.slice(5, 8)).toEqual(["resume", sessionId, "--upgrade-relaunch"]);
        expect(readFileSync(argvLogPath, "utf8")).not.toContain(ctrl.key.toString("hex"));

        // A command signed with the same key applies in the new fx.
        dropCommand(ctrl, sessionId, dir, "cmd-after", { op: "send_prompt", text: "AFTER_RELAUNCH_PROMPT" });
        expect((await waitForAck(ctrl, sessionId, dir, "cmd-after")).status).toBe("applied");
        await active.waitForReplyAndTurnEnd("AFTER_RELAUNCH_REPLY", TIMEOUT);

        // The command taken before the relaunch is still a replay after it.
        const beforeSends = () => gateway!.requests.filter((request) => request.body.includes("BEFORE_RELAUNCH_PROMPT")).length;
        const sentBefore = beforeSends();
        writeFileSync(join(dir, "inbox", ".cmd-before.tmp"), before);
        renameSync(join(dir, "inbox", ".cmd-before.tmp"), join(dir, "inbox", "cmd-before.json"));
        await waitFor("replay kept in rejected/", () => (existsSync(join(dir, "rejected", "cmd-before.json")) ? true : null));
        expect((await waitForAck(ctrl, sessionId, dir, "cmd-before")).status).toBe("applied");
        expect(beforeSends()).toBe(sentBefore);

        // An unsigned command is still refused.
        writeFileSync(join(dir, "inbox", ".cmd-unsigned.tmp"), JSON.stringify({ id: "cmd-unsigned", op: "quit", mode: "now" }));
        renameSync(join(dir, "inbox", ".cmd-unsigned.tmp"), join(dir, "inbox", "cmd-unsigned.json"));
        const unsignedAck = await waitForAck(ctrl, sessionId, dir, "cmd-unsigned");
        expect(unsignedAck.status).toBe("rejected");
        expect(unsignedAck.reason).toBe("bad_signature");

        dropCommand(ctrl, sessionId, dir, "cmd-quit", { op: "quit", mode: "when_rest_or_waiting" });
        expect((await waitForAck(ctrl, sessionId, dir, "cmd-quit")).status).toBe("applied");
        expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).not.toContain("relaunch failed");
        expect(readFileSync(stderrPath, "utf8")).not.toContain("control dir");
      },
      UPGRADE_TEST_TIMEOUT,
    );

    test(
      "the automatic upgrade relaunch at start, before any turn, keeps the control dir, and a signed command applies in the new session",
      async () => {
        root = mkdtempSync(join(tmpdir(), "fx-control-dir-s-"));
        const home = join(root, "home");
        const workspace = join(root, "ws");
        const controlRoot = join(root, "control");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(home, { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(stderrPath, "");
        const ctrl = new Controller(root, "start");
        const { installedFx, argvLogPath } = installFx(root);
        release = startUpgradeServer(root, argvLogPath);
        gateway = startDynamicFakeGateway(async (body) =>
          fakeGatewayFinalText(body.includes("AFTER_START_RELAUNCH") ? "AFTER_START_RELAUNCH_REPLY" : "UNEXPECTED"),
        );

        active = await TmuxSession.create({
          cmd: ctrl.command(installedFx, "", controlRoot),
          cwd: workspace,
          env: {
            ...gatewayEnv(home, gateway),
            FX_AUTO_UPGRADE: "1",
            FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
            FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200",
            FX_TEST_UPGRADE_IDLE_QUIET_MS: "100",
          },
          stderrPath,
          width: 100,
          height: 32,
        });
        const argv = await waitFor("the relaunch", () => relaunchArgv(argvLogPath), UPGRADE_TIMEOUT);
        expect(argv.slice(1, 4)).toEqual(["--control-dir", controlRoot, "--control-key-fd"]);
        await active.waitForComposer(TIMEOUT);

        // A session with no turn is not saved, so the new fx opens a fresh
        // one, with its own control folder.
        const fresh = await waitFor("the new session's control folder", () => {
          const sessions = readdirSync(controlRoot).filter((name) => name !== argv[6] && existsSync(join(controlRoot, name, "inbox")));
          return sessions.length === 1 ? sessions[0]! : null;
        }, TIMEOUT);
        const dir = join(controlRoot, fresh);
        dropCommand(ctrl, fresh, dir, "cmd-after-start", { op: "send_prompt", text: "AFTER_START_RELAUNCH" });
        expect((await waitForAck(ctrl, fresh, dir, "cmd-after-start")).status).toBe("applied");
        await active.waitForReplyAndTurnEnd("AFTER_START_RELAUNCH_REPLY", TIMEOUT);
        expect(readFileSync(stderrPath, "utf8")).not.toContain("--control-key-fd must give");
      },
      UPGRADE_TEST_TIMEOUT,
    );

    test(
      "with no control dir the upgrade relaunch is unchanged",
      async () => {
        // fx relaunches itself by its resolved path, and macOS's temp folder
        // is a symlink into /private, so the install path is resolved first.
        root = realpathSync(mkdtempSync(join(tmpdir(), "fx-control-dir-n-")));
        const home = join(root, "home");
        const workspace = join(root, "ws");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(home, { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(stderrPath, "");
        const { installedFx, argvLogPath } = installFx(root);
        release = startUpgradeServer(root, argvLogPath);
        gateway = startDynamicFakeGateway(async (body) =>
          fakeGatewayFinalText(body.includes("PLAIN_BEFORE") ? "PLAIN_BEFORE_REPLY" : "UNEXPECTED"),
        );

        active = await TmuxSession.create({
          cmd: shellQuote(installedFx),
          cwd: workspace,
          env: {
            ...gatewayEnv(home, gateway),
            FX_AUTO_UPGRADE: "1",
            FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
            FX_TEST_UPGRADE_IDLE_QUIET_MS: "3600000",
          },
          stderrPath,
          width: 100,
          height: 32,
        });
        await active.waitForComposer(TIMEOUT);
        await active.sendText("PLAIN_BEFORE");
        await active.waitForReplyAndTurnEnd("PLAIN_BEFORE_REPLY", TIMEOUT);
        await active.waitForText(UPDATE_READY_TEXT, UPGRADE_TIMEOUT);
        await active.sendHexBytes(["07"]);
        const argv = await waitFor("the relaunch", () => relaunchArgv(argvLogPath), UPGRADE_TIMEOUT);
        await active.waitForComposer(TIMEOUT);
        expect(argv[0]).toBe(installedFx);
        expect(argv[1]).toBe("resume");
        expect(argv[3]).toBe("--upgrade-relaunch");
        expect(argv).not.toContain("--control-dir");
        expect(argv).not.toContain("--control-key-fd");
        await active.sendText("/quit");
        expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).not.toContain("relaunch failed");
      },
      UPGRADE_TEST_TIMEOUT,
    );
  });
});
