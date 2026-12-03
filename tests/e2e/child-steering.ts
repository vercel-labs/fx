// A parent that starts subagent `worker`, sends it a message while its shell
// command runs, and then stops it, as the TUI's test "a parent's stop of a
// subagent turn stops the command its steering moved to the background" in
// `tui-gateway-stream-lifecycle.test.ts` does. `fx ask` and `fx acp` run the
// same script, so each shows that its child takes a parent's message as the
// TUI's child does.
import { existsSync, readFileSync } from "node:fs";
import { processAlive } from "./process-alive";
import { fakeGatewayFinalText, fakeGatewayToolCall, heldFakeGatewayFinalText, startDynamicFakeGateway } from "./tmux-helpers";

export const CHILD_STEERING_PROMPT = "Start the worker, steer it, then stop it.";
export const CHILD_STEERING_FEEDBACK = "CHILD_STEER_FEEDBACK: check the config while it runs.";
export const CHILD_STEERING_DONE = "CHILD_STEER_DONE";

export type ChildSteeringState = {
  /** The child's model requests so far. */
  childCalls: number;
  /** The child's request after the parent's message, or "" when none came. */
  steeredChildBody: string;
  /** Whether the child's command still ran when that request came. */
  aliveWhenSteered: boolean | null;
  /** The child's shell command, once it wrote its pid. */
  commandPid: number;
  /** Whether the command ended within 10 s of the parent's stop. */
  stoppedAfterStop: boolean | null;
};

async function waitUntil(done: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (!done() && Date.now() < deadline) await Bun.sleep(10);
  return done();
}

/**
 * Starts a fake gateway for the script. The child's first step runs a command
 * that writes its pid to `pidPath` and sleeps; its next step, the one after
 * the parent's message, is held until the stop cancels it.
 */
export function startChildSteeringGateway(pidPath: string, model: string) {
  const held = heldFakeGatewayFinalText();
  const state: ChildSteeringState = { childCalls: 0, steeredChildBody: "", aliveWhenSteered: null, commandPid: 0, stoppedAfterStop: null };
  const pidWritten = () => existsSync(pidPath) && readFileSync(pidPath, "utf8").trim() !== "";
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
      state.aliveWhenSteered = processAlive(Number(readFileSync(pidPath, "utf8").trim()));
      state.steeredChildBody = raw;
      return held.response;
    }
    if (raw.includes("childsteer-stop")) {
      state.commandPid = Number(readFileSync(pidPath, "utf8").trim());
      state.stoppedAfterStop = await waitUntil(() => !processAlive(state.commandPid), 10_000);
      return fakeGatewayFinalText(CHILD_STEERING_DONE);
    }
    if (raw.includes("childsteer-steer")) {
      // The child's next step comes once its command returned for the message.
      await waitUntil(() => state.steeredChildBody !== "", 10_000);
      return fakeGatewayToolCall("childsteer-stop", "subagent", { request: { action: "stop", agent: "worker" } });
    }
    if (raw.includes("childsteer-start")) {
      await waitUntil(pidWritten, 20_000);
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
      if (state.commandPid > 0 && processAlive(state.commandPid)) process.kill(state.commandPid, "SIGKILL");
      gateway.stop();
    },
  };
}
