// Cancelling a step with multiple concurrent deferred shells while a middle
// sibling has already finished must preserve every started call's outcome in
// order without dropping or re-running the finished sibling.
//
//   step has [A (6s), B (0.2s), C (6s)]; B completes while A and C run, user presses Esc
//   ├── follow-up request carries [A=aborted, B=DONE_B, C=aborted] in order   ESC-1
//   ├── marker files A.log, B.log, C.log each have 1 line                     ESC-1
//   └── reopened session (--resume last) shows B as Ran, not Cancelled        ESC-1
import type { Story } from "../run";

type ToolResultSummary = { callId: string; toolName: string; outputType: string; value: string };

const RUN_SCRIPT = [
  "#!/bin/sh",
  'label="$1"',
  'dur="$2"',
  'printf \'%s\\n\' "$$" > ".m/$label.pid"',
  'printf \'RUN\\n\' >> ".m/$label.log"',
  'sleep "$dur" &',
  "sp=$!",
  'trap \'kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null; exit 143\' TERM INT',
  'wait "$sp"',
  'printf \'DONE_%s\\n\' "$label"',
  'printf \'DONE\\n\' > ".m/$label.done"',
].join("\n") + "\n";

const shellSpec = (id: string, command: string) => ({
  id,
  tool: "shell",
  input: { request: { action: "run", profile: "clean", yield_time_ms: 30_000, command } },
});

export default [
  {
    name: "ESC-1: Escape during concurrent shells keeps completed sibling outcome and reports all started calls",
    setup: { mode: "full-access", recordResults: true, settings: { session_titles: false } },
    async run(fx, check) {
      await fx.box.run("mkdir -p /data/ws/.m");
      await fx.box.write("/data/ws/.m/run.sh", RUN_SCRIPT);
      await fx.box.run("chmod +x /data/ws/.m/run.sh");

      fx.model.callsBatch([
        shellSpec("call_A", "sh .m/run.sh A 6"),
        shellSpec("call_B", "sh .m/run.sh B 0.2"),
        shellSpec("call_C", "sh .m/run.sh C 6"),
      ]);
      fx.model.says("All done.");

      await fx.open();
      await fx.type("Run the tools.");

      // Poll with later=false so the virtual clock does not leap past yield_time_ms
      // while host sleep commands are still running.
      const ready = await fx.box.waitFor(
        "test -f /data/ws/.m/A.log && test -f /data/ws/.m/B.log && test -f /data/ws/.m/C.log && test -f /data/ws/.m/B.done",
        30,
      );
      check.way("all three commands started and B finished before Escape", ready);
      await fx.box.waitFor(
        'p=$(cat /data/ws/.m/B.pid 2>/dev/null || echo ""); [ -z "$p" ] || ! kill -0 "$p" 2>/dev/null',
        10,
      );
      await fx.shows("Ran sh .m/run.sh B", 15);

      await fx.press("Escape");
      await fx.shows("esc again to interrupt|esc esc", 10);
      await fx.press("Escape");
      const cancelled = await fx.shows("Cancelled", 30);
      if (!cancelled) {
        await fx.press("Escape");
        check.way("screen showed Cancelled after Escape", await fx.shows("Cancelled", 15));
      } else {
        check.way("screen showed Cancelled after Escape", true);
      }

      const persisted = await fx.box.waitFor(
        "grep -qE 'event=(interrupt_persisted|prompt_finish) ' /box/run/trace",
        30,
      );
      check.way("interrupted turn persisted before follow-up", persisted);

      await fx.type("Go on.");
      const doneShown = await fx.shows("All done.", 30);
      check.way("follow-up turn printed All done.", doneShown);
      await fx.box.waitFor(
        '[ "$(grep -cF -- "event=prompt_finish " /box/run/trace 2>/dev/null || echo 0)" -ge 2 ]',
        30,
      );
      await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30);

      await fx.look();
      const mainReqs = fx.all("model.request", { chat: "main" });
      const req2 = mainReqs[1];
      const results = (req2?.data.toolResults ?? []) as ToolResultSummary[];
      const ids = results.map((r) => r.callId);

      const summary = results.map((r) => `${r.callId}:${r.outputType}:${r.value.slice(0, 48)}`).join(" | ");
      check.result(
        `follow-up request has 3 tool results in order [call_A, call_B, call_C] (got ${JSON.stringify(ids)}: ${summary})`,
        ids.length === 3 && ids[0] === "call_A" && ids[1] === "call_B" && ids[2] === "call_C",
      );

      const resA = results.find((r) => r.callId === "call_A");
      const resB = results.find((r) => r.callId === "call_B");
      const resC = results.find((r) => r.callId === "call_C");
      check.result(
        `call_A reported aborted by user as error-text (got type=${resA?.outputType ?? "missing"})`,
        resA?.outputType === "error-text" && resA.value.includes("aborted by user"),
      );
      check.result(
        `call_B reported DONE_B and not aborted (got type=${resB?.outputType ?? "missing"})`,
        resB !== undefined && resB.outputType !== "error-text" && resB.value.includes("DONE_B") && !resB.value.includes("aborted by user"),
      );
      check.result(
        `call_C reported aborted by user as error-text (got type=${resC?.outputType ?? "missing"})`,
        resC?.outputType === "error-text" && resC.value.includes("aborted by user"),
      );

      const counts: Record<string, number> = {};
      for (const label of ["A", "B", "C"]) {
        const out = (await fx.box.run(`wc -l < /data/ws/.m/${label}.log 2>/dev/null || echo 0`)).out.trim();
        counts[label] = Number.parseInt(out, 10) || 0;
      }
      check.result(
        `marker logs each have 1 line (got ${JSON.stringify(counts)})`,
        counts.A === 1 && counts.B === 1 && counts.C === 1,
      );

      check.screens(await fx.screens(), ["Working", "Cancelled", "All done."]);

      // Quit and reopen with --resume last to verify replay presentation.
      await fx.type("/quit");
      await fx.box.waitFor("test -e /box/run/ended", 30);
      await fx.box.run("tmux kill-session -t fx 2>/dev/null || true");
      await fx.open("--resume last");
      await fx.shows("All done.", 30);

      const resumed = (await fx.box.run("tmux capture-pane -p -S - -t fx")).out;
      const lines = resumed.split("\n");
      const bRows = lines.filter((line) => line.includes("run.sh B"));
      const aRows = lines.filter((line) => line.includes("run.sh A"));
      const cRows = lines.filter((line) => line.includes("run.sh C"));
      check.result(
        `resumed screen shows B as Ran and not Cancelled (rows=${JSON.stringify(bRows)})`,
        bRows.length === 1 && bRows[0]!.includes("Ran") && !bRows[0]!.includes("Cancelled"),
      );
      check.result(
        `resumed screen shows A and C as Cancelled (A=${JSON.stringify(aRows)} C=${JSON.stringify(cRows)})`,
        aRows.length === 1 && aRows[0]!.includes("Cancelled") && cRows.length === 1 && cRows[0]!.includes("Cancelled"),
      );
    },
  },
] satisfies Story[];
