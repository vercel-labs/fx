// A parent that starts subagent `worker`, sends it a message while its shell
// command runs, and then stops it, as the TUI's test "a parent's stop of a
// subagent turn stops the command its steering moved to the background" in
// `tui-gateway-stream-lifecycle.test.ts` does. `fx ask` and `fx acp` run the
// same script, so each shows that its child takes a parent's message as the
// TUI's child does. With the ending `finish` or `fail`, the child's turn
// after the message ends on its own instead, and the parent waits for it and
// then closes the child, as the TUI's agent list closes it.
import { existsSync, readFileSync, watch, type FSWatcher } from "node:fs";
import { basename, dirname } from "node:path";
import { processAlive } from "./process-alive";
import { fakeGatewayFinalText, fakeGatewayToolCall, heldFakeGatewayFinalText, startDynamicFakeGateway } from "./tmux-helpers";

export const CHILD_STEERING_PROMPT = "Start the worker, steer it, then stop it.";
export const CHILD_STEERING_FEEDBACK = "CHILD_STEER_FEEDBACK: check the config while it runs.";
export const CHILD_STEERING_DONE = "CHILD_STEER_DONE";

/** How the child's turn after the parent's message ends: the parent's stop, or on its own, before the parent closes it. */
export type ChildSteeringEnding = "stop" | "finish" | "fail";

/** The bound the TUI keeps for the end of a steered command after a stop or a close. */
export const CHILD_STEERING_STOP_BOUND_MS = 10_000;

export type ChildSteeringState = {
  /** The child's model requests so far. */
  childCalls: number;
  /** The child's request after the parent's message, or "" when none came. */
  steeredChildBody: string;
  /** Whether the child's command still ran when that request came. */
  aliveWhenSteered: boolean | null;
  /** The child's shell command, once it wrote its pid. */
  commandPid: number;
  /** Whether the command ended within the bound of the parent's stop or close. */
  stoppedAfterStop: boolean | null;
};

/** What a test says when the steered command outlives the bound of the parent's stop or close. */
export function childSteeringStopFailure(state: ChildSteeringState): string {
  return `the steered command (pid ${state.commandPid}) still ran ${CHILD_STEERING_STOP_BOUND_MS} ms after the parent's stop or close`;
}

/** Whether `signal` resolves within `timeoutMs`. */
function withDeadline(signal: Promise<void>, timeoutMs: number): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<boolean>((resolve) => { timer = setTimeout(() => resolve(false), timeoutMs); });
  return Promise.race([signal.then(() => true), late]).finally(() => clearTimeout(timer));
}

/** `written` resolves once `path` holds text, on its folder's change events; `close` stops the watch. */
function fileWritten(path: string): { written: Promise<void>; close(): void } {
  let watcher: FSWatcher | null = null;
  const close = () => {
    watcher?.close();
    watcher = null;
  };
  const written = new Promise<void>((resolve) => {
    const settle = () => {
      if (!existsSync(path) || readFileSync(path, "utf8").trim() === "") return;
      close();
      resolve();
    };
    watcher = watch(dirname(path), (_event, name) => {
      if (name === null || name === basename(path)) settle();
    });
    // The file may have come before the watch began.
    settle();
  });
  return { written, close };
}

/**
 * Whether process `pid` ends within `timeoutMs`. The command is fx's child,
 * not the test's, so its end sends the test no signal: this checks
 * `kill(pid, 0)` every 10 ms until then.
 */
async function processEnds(pid: number, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (processAlive(pid) && Date.now() < deadline) await Bun.sleep(10);
  return !processAlive(pid);
}

/**
 * Starts a fake gateway for the script. The child's first step runs a command
 * that writes its pid to `pidPath` and sleeps. Its next step, the one after
 * the parent's message, is held until the stop cancels it, or with `finish`
 * or `fail` ends at once, with a reply or with HTTP 400.
 */
export function startChildSteeringGateway(pidPath: string, model: string, ending: ChildSteeringEnding = "stop") {
  const held = heldFakeGatewayFinalText();
  const state: ChildSteeringState = { childCalls: 0, steeredChildBody: "", aliveWhenSteered: null, commandPid: 0, stoppedAfterStop: null };
  let markSteered!: () => void;
  const steered = new Promise<void>((resolve) => { markSteered = resolve; });
  const pidFile = fileWritten(pidPath);
  const gateway = startDynamicFakeGateway(async (raw) => {
    const body = JSON.parse(raw);
    const latest = JSON.stringify(body.prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");
    if (latest.includes("CHILD_STEER_TASK") || latest.includes("CHILD_STEER_FEEDBACK")) {
      state.childCalls++;
      if (state.childCalls === 1) {
        return fakeGatewayToolCall("childsteer-shell", "shell", {
          request: { action: "run", command: `printf %s $$ > ${JSON.stringify(pidPath)}; exec sleep 90`, yield_time_ms: 30_000, timeout_ms: 600_000 },
        });
      }
      if (state.steeredChildBody === "") {
        state.aliveWhenSteered = processAlive(Number(readFileSync(pidPath, "utf8").trim()));
        state.steeredChildBody = raw;
        markSteered();
      }
      if (ending === "finish") return fakeGatewayFinalText("CHILD_STEER_CHILD_FINISHED");
      if (ending === "fail") {
        return new Response(JSON.stringify({ error: { message: "The child's request is refused.", type: "invalid_request_error" } }), {
          status: 400,
          headers: { "content-type": "application/json" },
        });
      }
      return held.response;
    }
    if (raw.includes("childsteer-stop") || raw.includes("childsteer-close")) {
      state.commandPid = Number(readFileSync(pidPath, "utf8").trim());
      state.stoppedAfterStop = await processEnds(state.commandPid, CHILD_STEERING_STOP_BOUND_MS);
      return fakeGatewayFinalText(CHILD_STEERING_DONE);
    }
    if (raw.includes("childsteer-wait")) {
      return fakeGatewayToolCall("childsteer-close", "subagent", { request: { action: "close", agent: "worker" } });
    }
    if (raw.includes("childsteer-steer")) {
      // The child's next step comes once its command returned for the message.
      await withDeadline(steered, 10_000);
      if (ending === "stop") return fakeGatewayToolCall("childsteer-stop", "subagent", { request: { action: "stop", agent: "worker" } });
      // The wait returns once the child's turn has ended and reported.
      return fakeGatewayToolCall("childsteer-wait", "subagent", { request: { action: "wait" } });
    }
    if (raw.includes("childsteer-start")) {
      await withDeadline(pidFile.written, 20_000);
      return fakeGatewayToolCall("childsteer-steer", "subagent", {
        request: { action: "message", agent: "worker", message: CHILD_STEERING_FEEDBACK },
      });
    }
    return fakeGatewayToolCall("childsteer-start", "subagent", {
      request: { action: "message", agent: "worker", message: "CHILD_STEER_TASK: run the prepared command." },
    });
  }, { models: [{ id: model, type: "language", tags: ["tool-use"] }] });
  return {
    gateway,
    state,
    /** Ends the held step and the command, whatever the run left. */
    cleanup() {
      held.release("CHILD_STEER_LATE");
      pidFile.close();
      const pid = state.commandPid > 0 ? state.commandPid : existsSync(pidPath) ? Number(readFileSync(pidPath, "utf8").trim()) : 0;
      if (pid > 0 && processAlive(pid)) process.kill(pid, "SIGKILL");
      gateway.stop();
    },
  };
}
