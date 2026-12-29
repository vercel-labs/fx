// Concurrent deferred shell + read_file in the same step: when an earlier
// shell modifies a file while read_file finishes ahead of it, the stale read
// is replaced with an error instead of returning old content, while an
// untouched sibling read stays valid.
//
//   step has [shell(modifies target.txt), read_file(target.txt), read_file(keep.txt)]
//   ├── target.txt -> error-text stale message + stale_concurrent_read trace  STALE-1
//   └── keep.txt   -> text result with KEEP_ME, no stale_concurrent_read      STALE-1
import type { Story } from "../run";

const STALE_READ_MESSAGE = "File changed while an earlier call in this step was running; call read_file again.";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

export default [
  {
    name: "STALE-1: read_file flags stale content when an earlier concurrent shell modifies the file",
    setup: { mode: "auto", recordResults: true },
    async run(fx, check) {
      await fx.box.write("/data/ws/target.txt", "OLD_CONTENT\n");
      await fx.box.write("/data/ws/keep.txt", "KEEP_ME\n");

      fx.model.callsBatch([
        {
          id: "sh_1",
          tool: "shell",
          input: {
            request: {
              action: "run",
              profile: "clean",
              yield_time_ms: 5_000,
              command: "sleep 0.25; printf 'NEW_INPLACE\\n' > target.txt",
            },
          },
        },
        { id: "rd_target", tool: "read_file", input: { path: "target.txt" } },
        { id: "rd_keep", tool: "read_file", input: { path: "keep.txt" } },
      ]);
      fx.model.says("STALE CHECK DONE");

      await fx.open();
      await fx.type("Check concurrent read freshness.");
      await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("STALE CHECK DONE", 15);
      await fx.look();

      const req2 = fx.all("model.request")[1];
      const results = (req2?.data.toolResults ?? []) as ToolResultSummary[];
      const targetRes = results.find((r) => r.callId === "rd_target");
      const keepRes = results.find((r) => r.callId === "rd_keep");
      const disk = await fx.box.read("/data/ws/target.txt");

      check.result(
        `target.txt result is stale error-text (got type=${targetRes?.outputType ?? "missing"})`,
        targetRes?.outputType === "error-text" && targetRes.value === STALE_READ_MESSAGE && !targetRes.value.includes("OLD_CONTENT"),
      );
      check.result(
        `keep.txt result stayed text with KEEP_ME (got type=${keepRes?.outputType ?? "missing"})`,
        keepRes?.outputType === "text" && keepRes.value.includes("KEEP_ME"),
      );
      check.result("target.txt on disk holds NEW_INPLACE", disk === "NEW_INPLACE\n");

      const traceLines = (await fx.box.read("/box/run/trace")).split("\n");
      const staleTarget = traceLines.some((l) => l.includes("event=stale_concurrent_read") && l.includes("call_id=rd_target"));
      const staleKeep = traceLines.some((l) => l.includes("event=stale_concurrent_read") && l.includes("call_id=rd_keep"));
      check.way(`trace logged stale_concurrent_read for rd_target=${staleTarget} and rd_keep=${staleKeep}`, staleTarget && !staleKeep);
      check.screens(await fx.screens(), ["Working", "STALE CHECK DONE"]);
    },
  },
] satisfies Story[];
