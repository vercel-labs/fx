// Eligible shell tool calls start while the model is still streaming a later
// call in the same reply, run once, and stay preserved if the reply is later
// blocked by the content filter.
//
//   reply emits completed shell call c0, then begins streaming c1
//   ├── stream finishes with tool-calls: c0 starts before finish, both run once,
//   │   and the next request carries both outputs                                  ES-1
//   └── stream ends with content_filter: c0 starts before refusal, runs once,
//       is carried into the retry request, stays visible, and survives resume      ES-2
import type { Story } from "../run";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

const PROBE_SCRIPT = [
  "#!/bin/sh",
  'label="$1"',
  'tok="$2"',
  'gate="$3"',
  'printf \'x\\n\' >> ".m/$label.count"',
  'if [ -n "$gate" ] && [ ! -f ".m/$gate" ]; then : > ".m/$label.early"; fi',
  ': > ".m/$label.started.tmp" && mv ".m/$label.started.tmp" ".m/$label.started"',
  'if [ -n "$gate" ]; then',
  "  i=0",
  '  while [ "$i" -lt 400 ] && [ ! -f ".m/$gate" ]; do sleep 0.02; i=$((i + 1)); done',
  "fi",
  'printf \'%s\\n\' "$tok"',
].join("\n") + "\n";

const USAGE = { inputTokens: { total: 9000, noCache: 0, cacheRead: 4242, cacheWrite: 0 }, outputTokens: { total: 1 } };

const shellInput = (command: string) => ({
  request: { action: "run", profile: "clean", yield_time_ms: 30_000, command },
});

const streamedCall = (id: string, command: string) => {
  const input = shellInput(command);
  return [
    { type: "tool-input-start", id, toolName: "shell" },
    { type: "tool-input-delta", id, delta: JSON.stringify(input) },
    { type: "tool-input-end", id },
    { type: "tool-call", toolCallId: id, toolName: "shell", input },
  ];
};

const readCount = async (fx: Parameters<Story["run"]>[0], label: string) => {
  const out = (await fx.box.run(`wc -l < /data/ws/.m/${label}.count 2>/dev/null || echo 0`)).out.trim();
  return Number.parseInt(out, 10) || 0;
};

const setupProbe = async (fx: Parameters<Story["run"]>[0]) => {
  await fx.box.run("mkdir -p /data/ws/.m");
  await fx.box.write("/data/ws/.m/probe.sh", PROBE_SCRIPT);
  await fx.box.run("chmod +x /data/ws/.m/probe.sh");
};

export default [
  {
    name: "ES-1: first shell call starts while the second is still streaming and both run once",
    setup: { mode: "full-access", recordResults: true, settings: { session_titles: false } },
    async run(fx, check) {
      await setupProbe(fx);
      const c1Input = shellInput("sh .m/probe.sh c1 ES_C1_OK");
      fx.model.streams([
        ...streamedCall("es_c0", "sh .m/probe.sh c0 ES_C0_OK c0.go"),
        { type: "tool-input-start", id: "es_c1", toolName: "shell" },
        { waitFile: "/data/ws/.m/c0.started", seconds: 3 },
        { type: "tool-input-delta", id: "es_c1", delta: JSON.stringify(c1Input) },
        { type: "tool-input-end", id: "es_c1" },
        { type: "tool-call", toolCallId: "es_c1", toolName: "shell", input: c1Input },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: USAGE },
        { touch: "/data/ws/.m/c0.go" },
      ]);
      fx.model.says("ES_TWO_DONE");

      await fx.open();
      await fx.type("Run both commands.");
      // Poll with later=false so the virtual clock does not leap past yield_time_ms while c0 waits on its gate.
      const finished = await fx.box.waitFor(
        '[ "$(grep -cF -- "event=prompt_finish " /box/run/trace 2>/dev/null || echo 0)" -ge 1 ]',
        30,
      );
      check.way("turn finished cleanly", finished);
      check.way("final reply appeared", await fx.shows("ES_TWO_DONE", 15));

      await fx.look();
      const waitEv = fx.all("model.stream_wait")[0];
      const earlyMarker = (await fx.box.run("test -f /data/ws/.m/c0.early")).code === 0;
      check.way(`c0 started before stream finished (stream_wait.found=${String(waitEv?.data.found)}, early_marker=${earlyMarker})`, waitEv?.data.found === true && earlyMarker);

      const startIdx = fx.timeline.findIndex((e) => e.room === "trace" && e.name === "execution_start" && e.data.call_id === "es_c0");
      const termIdx = fx.timeline.findIndex((e) => e.room === "trace" && e.name === "sse_termination");
      check.way(`c0 execution_start preceded sse_termination (start=${startIdx}, term=${termIdx})`, startIdx >= 0 && termIdx >= 0 && startIdx < termIdx);
      check.way(`trace logged early_start once and early_carried zero times (start=${fx.count("trace.early_start")}, carried=${fx.count("trace.early_carried")})`, fx.count("trace.early_start") === 1 && fx.count("trace.early_carried") === 0);

      const c0Count = await readCount(fx, "c0");
      const c1Count = await readCount(fx, "c1");
      check.result(`each command ran once (c0=${c0Count}, c1=${c1Count})`, c0Count === 1 && c1Count === 1);

      const mainReqs = fx.all("model.request", { chat: "main" });
      const results = (mainReqs[1]?.data.toolResults ?? []) as ToolResultSummary[];
      const ids = results.map((r) => r.callId);
      const r0 = results.find((r) => r.callId === "es_c0");
      const r1 = results.find((r) => r.callId === "es_c1");
      check.result(
        `second request carried both tool outputs in order (reqs=${mainReqs.length}, ids=${JSON.stringify(ids)}, r0=${r0?.outputType ?? "missing"}, r1=${r1?.outputType ?? "missing"})`,
        mainReqs.length === 2 &&
          ids.length === 2 &&
          ids[0] === "es_c0" &&
          ids[1] === "es_c1" &&
          r0?.outputType !== "error-text" &&
          r1?.outputType !== "error-text" &&
          !!r0?.value.includes("ES_C0_OK") &&
          !!r1?.value.includes("ES_C1_OK"),
      );
      const lines = (await fx.screen()).split("\n");
      const c0Rows = lines.filter((l) => l.includes("probe.sh c0"));
      const c1Rows = lines.filter((l) => l.includes("probe.sh c1"));
      check.result(
        `screen shows both calls as Ran once (c0=${JSON.stringify(c0Rows)}, c1=${JSON.stringify(c1Rows)})`,
        c0Rows.length === 1 && c0Rows[0]!.includes("Ran") && !c0Rows[0]!.includes("Cancelled") &&
          c1Rows.length === 1 && c1Rows[0]!.includes("Ran") && !c1Rows[0]!.includes("Cancelled"),
      );
      check.screens(await fx.screens(), ["Working", "ES_TWO_DONE"]);
    },
  },
  {
    name: "ES-2: content filter after early start keeps first shell call single-run, visible, and intact on resume",
    setup: { mode: "full-access", recordResults: true, saveRequests: true, settings: { session_titles: false } },
    async run(fx, check) {
      await setupProbe(fx);
      fx.model.streams([
        ...streamedCall("es_r0", "sh .m/probe.sh c0 ES_REFUSE_OK c0.go"),
        { type: "tool-input-start", id: "es_r1", toolName: "shell" },
        { waitFile: "/data/ws/.m/c0.started", seconds: 3 },
        { type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } },
        { touch: "/data/ws/.m/c0.go" },
      ]);
      fx.model.says("ES_REFUSE_DONE");

      await fx.open();
      await fx.type("Run before refusal.");
      const finished = await fx.box.waitFor(
        '[ "$(grep -cF -- "event=prompt_finish " /box/run/trace 2>/dev/null || echo 0)" -ge 1 ]',
        30,
      );
      check.way("turn finished cleanly after refusal", finished);
      check.way("fallback reply appeared", await fx.shows("ES_REFUSE_DONE", 15));

      await fx.look();
      const waitEv = fx.all("model.stream_wait")[0];
      const earlyMarker = (await fx.box.run("test -f /data/ws/.m/c0.early")).code === 0;
      check.way(`c0 started before content_filter finished (stream_wait.found=${String(waitEv?.data.found)}, early_marker=${earlyMarker})`, waitEv?.data.found === true && earlyMarker);
      check.way(`trace logged early_start once and early_carried once (start=${fx.count("trace.early_start")}, carried=${fx.count("trace.early_carried")})`, fx.count("trace.early_start") === 1 && fx.count("trace.early_carried") === 1);

      const c0Count = await readCount(fx, "c0");
      check.result(`c0 ran exactly once (c0=${c0Count})`, c0Count === 1);

      const mainReqs = fx.all("model.request", { chat: "main" });
      const results = (mainReqs[1]?.data.toolResults ?? []) as ToolResultSummary[];
      const r0 = results.find((r) => r.callId === "es_r0");
      let hasAssistantCall = false;
      let hasIncompleteCall = false;
      if (mainReqs.length >= 2) {
        const req2 = JSON.parse(await fx.box.read("/box/run/req-2.json")) as { prompt?: Array<{ role?: string; content?: unknown }> };
        for (const m of req2.prompt ?? []) {
          if (m.role !== "assistant" || !Array.isArray(m.content)) continue;
          for (const p of m.content as Array<{ type?: string; toolCallId?: string }>) {
            if (p?.type !== "tool-call") continue;
            if (p.toolCallId === "es_r0") hasAssistantCall = true;
            if (p.toolCallId === "es_r1") hasIncompleteCall = true;
          }
        }
      }
      check.result(
        `retry request carried es_r0 call and result without es_r1 (reqs=${mainReqs.length}, hasR0=${hasAssistantCall}, hasR1=${hasIncompleteCall}, r0=${r0?.outputType ?? "missing"})`,
        mainReqs.length >= 2 && hasAssistantCall && !hasIncompleteCall && r0?.outputType !== "error-text" && !!r0?.value.includes("ES_REFUSE_OK"),
      );

      const liveScreen = await fx.screen();
      const liveRows = liveScreen.split("\n").filter((l) => l.includes("probe.sh c0"));
      check.result(`live screen shows c0 as Ran (rows=${JSON.stringify(liveRows)})`, liveRows.length === 1 && liveRows[0]!.includes("Ran") && !liveRows[0]!.includes("Cancelled"));
      check.screens(await fx.screens(), ["Working", "ES_REFUSE_DONE"]);

      await fx.type("/quit");
      await fx.box.waitFor("test -e /box/run/ended", 30);
      await fx.open("--resume last");
      check.way("resumed session showed fallback reply", await fx.shows("ES_REFUSE_DONE", 30));

      const resumed = await fx.screen();
      const resumedRows = resumed.split("\n").filter((l) => l.includes("probe.sh c0"));
      const countAfterResume = await readCount(fx, "c0");
      check.result(
        `resumed screen shows c0 as Ran once and did not rerun (rows=${JSON.stringify(resumedRows)}, count=${countAfterResume})`,
        resumedRows.length === 1 && resumedRows[0]!.includes("Ran") && !resumedRows[0]!.includes("Cancelled") && countAfterResume === 1,
      );
    },
  },
] satisfies Story[];
