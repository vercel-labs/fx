// TTY shell interact failure parity and timeout settlement:
//
//   model runs an interactive TTY shell and sends "exit 124\n" via interact
//   └── interact exits 124 -> error-text result, result_kind=error        TTY-2
//   model runs a TTY shell ("sleep 30") with timeout_ms=200
//   └── timeout settles without pairing state="running" + TimeoutExpired  TTY-2
import type { Story } from "../run";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

const parseJson = (raw: string | undefined): Record<string, unknown> | null => {
  if (!raw) return null;
  try { return JSON.parse(raw) as Record<string, unknown>; } catch { return null; }
};

export default [
  {
    name: "TTY-2: TTY interact with chars reports failure on exit 124 and settles timeout without running error",
    setup: { mode: "auto", recordResults: true },
    async run(fx, check) {
      fx.model.calls("shell", { request: { action: "run", command: "sh", tty: true, profile: "clean", yield_time_ms: 500, timeout_ms: 10_000 } });
      fx.model.calls("shell", { request: { action: "interact", session_id: "{{last_session_id}}", chars: "exit 124\n", yield_time_ms: 5_000 } });
      fx.model.calls("shell", { request: { action: "run", command: "sleep 30", tty: true, profile: "clean", timeout_ms: 200, yield_time_ms: 500 } });
      fx.model.says("TTY DONE");

      await fx.open();
      await fx.type("Run the TTY checks.");
      await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("TTY DONE", 15);
      await fx.look();

      const lastReq = fx.all("model.request").at(-1);
      const results = (lastReq?.data.toolResults ?? []) as ToolResultSummary[];
      const interactRes = results.find((r) => r.callId === "call_2");
      const interactBody = parseJson(interactRes?.value);
      const timeoutRes = results.find((r) => r.callId === "call_3");
      const timeoutBody = parseJson(timeoutRes?.value);

      check.result(
        `interact exit 124 returned error-text (got type=${interactRes?.outputType ?? "missing"}, state=${String(interactBody?.state)}, exit=${String(interactBody?.exit_code)})`,
        interactRes?.outputType === "error-text" && interactBody?.state === "completed" && interactBody?.exit_code === 124,
      );
      check.result(
        `TTY timeout settled without running+TimeoutExpired (got type=${timeoutRes?.outputType ?? "missing"}, state=${String(timeoutBody?.state)}, error=${String(timeoutBody?.error)})`,
        timeoutRes?.outputType === "error-text" &&
          timeoutBody?.error === "TimeoutExpired" &&
          timeoutBody?.state !== "running",
      );

      const traceLines = (await fx.box.read("/box/run/trace")).split("\n");
      const afterInteract = traceLines.find((l) => l.includes("event=after_tool_execution") && l.includes("call_id=call_2"));
      const afterTimeout = traceLines.find((l) => l.includes("event=after_tool_execution") && l.includes("call_id=call_3"));
      const settleRunning = traceLines.some((l) => l.includes("event=tty_timeout_settle") && l.includes("state=running"));

      check.way(`interact trace recorded result_kind=error (line: ${afterInteract ?? "missing"})`, Boolean(afterInteract?.includes("result_kind=error")));
      check.way(`timeout trace recorded result_kind=error (line: ${afterTimeout ?? "missing"})`, Boolean(afterTimeout?.includes("result_kind=error")));
      check.way("no tty_timeout_settle trace event ended in state=running", !settleRunning);

      const drawn = await fx.screens();
      check.screens(drawn, ["Working", "TTY DONE"]);
      check.result("no screen pairs Still running sleep 30 with TimeoutExpired", !drawn.some((s) => s.includes("Still running sleep 30") && s.includes("TimeoutExpired")));
    },
  },
] satisfies Story[];
