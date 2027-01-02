// A stream monitor(start) in a step with a trailing call defers its 2 s first
// look so the trailing read_file starts and finishes right away instead of
// waiting behind the monitor, while the monitor still completes its first look
// and starts cleanly before the step finishes.
//
//   step has [monitor(start, sleep 30), read_file("note.txt")]
//   ├── read_file finishes < 1,000 ms after monitor execution_start    MON-DEFER-1
//   ├── monitor completes first look and reports started               MON-DEFER-1
//   └── step tree and terminal screens match                           MON-DEFER-1
import type { Story } from "../run";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

export default [
  {
    name: "MON-DEFER-1: stream monitor(start) defers firstLook so trailing read_file finishes immediately",
    setup: {
      mode: "full-access",
      recordResults: true,
      settings: { experimental: { monitor: true }, session_titles: false },
    },
    async run(fx, check) {
      try {
        await fx.box.write("/data/ws/note.txt", "SIM_DEFER_NOTE\n");
        fx.model.callsBatch([
          {
            id: "call_mon",
            tool: "monitor",
            input: { action: "start", command: "printf '%s\\n' $$ > mon.pid; exec sleep 30", label: "bg" },
          },
          {
            id: "call_read",
            tool: "read_file",
            input: { path: "note.txt" },
          },
        ]);
        fx.model.says("SIM_DEFER_DONE");

        await fx.open();
        await fx.type("Start the monitor and read note.txt.");

        // Poll with later=false so the Mac virtual clock does not leap between
        // monitor execution_start and read_file execution_result.
        const finished = await fx.box.waitFor(
          "grep -qF -- 'event=prompt_finish ' /box/run/trace 2>/dev/null",
          30,
        );
        check.way("turn finished", finished);
        await fx.shows("SIM_DEFER_DONE", 15);
        await fx.box.waitFor("grep -q action=EndTurn /box/run/trace 2>/dev/null", 30);

        const alive = (
          await fx.box.run(
            'p=$(cat /data/ws/mon.pid 2>/dev/null || echo ""); case "$p" in ""|*[!0-9]*) exit 1 ;; *) kill -0 "$p" 2>/dev/null ;; esac',
          )
        ).code === 0;
        check.result("monitor child process is still alive after turn end", alive);

        await fx.look();

        const monStart = fx.all("trace.execution_start", { call_id: "call_mon" })[0];
        const monEnd = fx.all("trace.execution_result", { call_id: "call_mon" })[0];
        const readEnd = fx.all("trace.execution_result", { call_id: "call_read" })[0];
        check.way("trace recorded monitor start/end and read_file end", Boolean(monStart && monEnd && readEnd));

        if (monStart && monEnd && readEnd) {
          const readDelta = readEnd.at - monStart.at;
          const monDelta = monEnd.at - monStart.at;
          check.way(
            `read_file finished < 1,000 ms after monitor started (got ${readDelta} ms, monitor took ${monDelta} ms)`,
            readDelta < 1_000,
          );
          check.way(
            `monitor still completed its firstLook before finishing (got ${monDelta} ms)`,
            monDelta >= 1_500,
          );
        }

        const mainReqs = fx.all("model.request", { chat: "main" });
        const results = (mainReqs[1]?.data.toolResults ?? []) as ToolResultSummary[];
        const monRes = results.find((r) => r.callId === "call_mon");
        const readRes = results.find((r) => r.callId === "call_read");
        check.result(
          `monitor started cleanly (got type=${monRes?.outputType ?? "missing"} value=${(monRes?.value ?? "").slice(0, 80)})`,
          monRes !== undefined && monRes.outputType !== "error-text" && monRes.value.includes("started."),
        );
        check.result(
          `read_file returned note content (got type=${readRes?.outputType ?? "missing"})`,
          readRes !== undefined && readRes.outputType !== "error-text" && readRes.value.includes("SIM_DEFER_NOTE"),
        );

        check.tree(`
          turn
            step 1
              chat saved
              request sent
              model answered: tool-calls
              tool monitor
                permission: once
                tool starts
                tool ends
              tool read_file
                permission: once
                tool starts
                tool ends
            step 2
              chat saved
              request sent
              model answered: stop
            turn ends
        `);
        check.screens(await fx.screens(), ["Started monitor", "SIM_DEFER_DONE"]);
      } finally {
        await fx.box.run(
          'p=$(cat /data/ws/mon.pid 2>/dev/null || echo ""); case "$p" in ""|*[!0-9]*) ;; *) kill -9 "$p" 2>/dev/null || true ;; esac',
        );
      }
    },
  },
] satisfies Story[];
