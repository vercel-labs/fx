// Short-yield deferred shell alongside a slower sibling in the same step:
// when the shorter-yield shell exits while its sibling is still running, both
// shells return completed output (regardless of call order) and every admitted
// managed-execution entry is released and destroyed.
//
//   step 1: [c_long (yield 5000ms), c_short (yield 80ms)]  -> both completed  PENDING-1
//   step 2: [c_short2 (yield 80ms), c_long2 (yield 5000ms)] -> both completed PENDING-1
import type { Story } from "../run";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

const runCall = (id: string, command: string, yieldMs: number) => ({
  id,
  tool: "shell",
  input: { request: { action: "run", command, profile: "clean", yield_time_ms: yieldMs } },
});

const parseJson = (raw: string | undefined): Record<string, unknown> | null => {
  if (!raw) return null;
  try { return JSON.parse(raw) as Record<string, unknown>; } catch { return null; }
};

export default [
  {
    name: "PENDING-1: short-yield deferred shell returns completed output when it exits while sibling runs",
    setup: { mode: "auto", recordResults: true },
    async run(fx, check) {
      fx.model.callsBatch([
        runCall("c_long", "sleep 0.6; echo LONG_DONE", 5_000),
        runCall("c_short", "sleep 0.2; echo SHORT_DONE", 80),
      ]);
      fx.model.callsBatch([
        runCall("c_short2", "sleep 0.2; echo SHORT_DONE2", 80),
        runCall("c_long2", "sleep 0.6; echo LONG_DONE2", 5_000),
      ]);
      fx.model.says("PENDING DONE");

      await fx.open();
      await fx.type("Run both deferred shell batches.");
      // Wait in real time (later=false) so macOS clock.dylib does not jump
      // fx's yield_time_ms ahead of SIP-protected /bin/sleep child processes.
      await fx.box.waitFor("grep -qF -- 'event=prompt_finish ' /box/run/trace 2>/dev/null", 30);
      await fx.shows("PENDING DONE", 15);
      await fx.look();

      const reqs = fx.all("model.request");
      const checkCall = (reqIndex: number, id: string, token: string) => {
        const list = (reqs[reqIndex]?.data.toolResults ?? []) as ToolResultSummary[];
        const res = list.find((r) => r.callId === id);
        const body = parseJson(res?.value);
        const delta = typeof body?.output_delta === "string" ? body.output_delta : "";
        check.result(
          `${id} in req ${reqIndex + 1} completed with ${token} (type=${res?.outputType ?? "missing"}, state=${String(body?.state)}, exit=${String(body?.exit_code)})`,
          res?.outputType === "text" && body?.state === "completed" && body?.exit_code === 0 && delta.includes(token),
        );
      };

      checkCall(1, "c_long", "LONG_DONE");
      checkCall(1, "c_short", "SHORT_DONE");
      checkCall(2, "c_short2", "SHORT_DONE2");
      checkCall(2, "c_long2", "LONG_DONE2");

      const traceLines = (await fx.box.read("/box/run/trace")).split("\n");
      const seenIds = new Set<string>();
      const destroyedIds = new Set<string>();
      for (const line of traceLines) {
        if (!line.includes("event=execution.entry.")) continue;
        const id = /\bid=([^\s]+)/.exec(line)?.[1];
        if (!id || !id.startsWith("shell-")) continue;
        seenIds.add(id);
        if (line.includes("event=execution.entry.released") && line.includes("pending_delete=true") && line.includes("destroy=true")) {
          destroyedIds.add(id);
        }
      }
      check.way(
        `all 4 admitted shell entries released with pending_delete=true destroy=true (destroyed=${destroyedIds.size}/${seenIds.size})`,
        seenIds.size === 4 && destroyedIds.size === 4,
      );
      check.screens(await fx.screens(), ["Working", "PENDING DONE"]);
    },
  },
] satisfies Story[];
