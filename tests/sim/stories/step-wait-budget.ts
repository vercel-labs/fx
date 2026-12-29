// Step-wide shell wait budget: multiple long-yield interact calls in one step
// share the single 120 s step wait ceiling instead of waiting 120 s each.
//
//   step 1: shell run "sleep 600" (yield_time_ms=0) -> session shell-1
//   step 2: [c_int_1, c_int_2, c_int_3] each yield_time_ms=120000 on shell-1
//           └── total virtual step wait stays near 120 s (< 200 s),
//               all three return state="running" without ExecutionBusy  BUDGET-1
//   step 3: shell stop shell-1 (force=true)
import type { Story } from "../run";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

const parseJson = (raw: string | undefined): Record<string, unknown> | null => {
  if (!raw) return null;
  try { return JSON.parse(raw) as Record<string, unknown>; } catch { return null; }
};

const interactCall = (id: string, yieldMs: number) => ({
  id,
  tool: "shell",
  input: { request: { action: "interact", session_id: "shell-1", yield_time_ms: yieldMs } },
});

export default [
  {
    name: "BUDGET-1: repeated 120s interact calls in one step share a single 120s wait ceiling",
    setup: { mode: "auto", recordResults: true },
    async run(fx, check) {
      fx.model.calls("shell", { request: { action: "run", command: "sleep 600", profile: "clean", yield_time_ms: 0 } });
      fx.model.callsBatch([
        interactCall("c_int_1", 120_000),
        interactCall("c_int_2", 120_000),
        interactCall("c_int_3", 120_000),
      ]);
      fx.model.calls("shell", { request: { action: "stop", session_id: "shell-1", force: true } });
      fx.model.says("BUDGET DONE");

      await fx.open();
      await fx.type("Wait across three interact calls.");
      // Advance virtual box clock across the 120 s (or unfixed 360 s) wait.
      await fx.until("trace.prompt_finish", 1, 600);
      await fx.shows("BUDGET DONE", 15);
      await fx.look();

      const req3 = fx.all("model.request")[2];
      const results = (req3?.data.toolResults ?? []) as ToolResultSummary[];
      const ids = ["c_int_1", "c_int_2", "c_int_3"] as const;
      for (const id of ids) {
        const res = results.find((r) => r.callId === id);
        const body = parseJson(res?.value);
        check.result(
          `${id} returned running without ExecutionBusy (type=${res?.outputType ?? "missing"}, state=${String(body?.state)}, running_ms=${String(body?.running_ms)})`,
          res?.outputType === "text" && body?.state === "running" && !(res.value.includes("ExecutionBusy")),
        );
      }

      const traceLines = (await fx.box.read("/box/run/trace")).split("\n");
      const tsOf = (event: string, callId: string): number | null => {
        const line = traceLines.find((l) => l.includes(`event=${event}`) && l.includes(`call_id=${callId}`));
        return line ? Number(line.slice(0, 13)) : null;
      };
      const start1 = tsOf("execution_start", "c_int_1");
      const end1 = tsOf("execution_result", "c_int_1");
      const end2 = tsOf("execution_result", "c_int_2");
      const end3 = tsOf("execution_result", "c_int_3");
      const totalMs = start1 !== null && end3 !== null ? end3 - start1 : null;
      const tail2Ms = end1 !== null && end2 !== null ? end2 - end1 : null;
      const tail3Ms = end1 !== null && end3 !== null ? end3 - end1 : null;

      check.way(
        `step 2 virtual elapsed c_int_1..c_int_3=${String(totalMs)} ms (expected < 200000 ms)`,
        totalMs !== null && totalMs < 200_000,
      );
      check.way(
        `post-budget tail deltas c_int_2=${String(tail2Ms)} ms, c_int_3=${String(tail3Ms)} ms (expected <= 5000 ms)`,
        tail2Ms !== null && tail3Ms !== null && tail2Ms <= 5_000 && tail3Ms <= 5_000,
      );
      check.screens(await fx.screens(), ["Working", "BUDGET DONE"]);
    },
  },
] satisfies Story[];
