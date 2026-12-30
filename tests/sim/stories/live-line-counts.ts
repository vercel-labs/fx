// Live line counts appear on pending write_file and edit_file rows while an
// earlier tty shell holds the batch, then settle to exact file diff counts.
import type { Story } from "../run";

const WRITE_BODY = Array.from({ length: 140 }, (_, i) => `row-${i + 1}\n`).join("");
const INITIAL_A = Array.from({ length: 10 }, (_, i) => `l${i + 1}\n`).join("");
const OLD_BODY = "l1\nl2\nl3\nl4\n";
const NEW_BODY = Array.from({ length: 18 }, (_, i) => `n${i + 1}\n`).join("");

const GATE_SCRIPT = [
  "#!/bin/sh",
  "printf 'ready\\n' > gate.ready",
  "read _ < gate.fifo",
  "printf 'done\\n'",
].join("\n") + "\n";

export default [
  {
    name: "LIVE-1: pending write_file and edit_file rows show live line counts while held behind a tty shell",
    setup: { mode: "full-access", settings: { session_titles: false } },
    async run(fx, check) {
      await fx.box.write("/data/ws/a.zig", INITIAL_A);
      await fx.box.write("/data/ws/gate.sh", GATE_SCRIPT);
      await fx.box.run("chmod +x /data/ws/gate.sh && mkfifo /data/ws/gate.fifo");

      fx.model.callsBatch([
        { id: "g1", tool: "shell", input: { action: "run", command: "sh gate.sh", tty: true, yield_time_ms: 30_000 } },
        { id: "w1", tool: "write_file", input: { path: "out.txt", content: WRITE_BODY } },
        { id: "e1", tool: "edit_file", input: { path: "a.zig", old_string: OLD_BODY, new_string: NEW_BODY } },
      ]);
      fx.model.says("LIVE_DONE");

      await fx.open();
      await fx.type("Run gate then write and edit.");
      check.way("gate script started", await fx.box.waitFor("test -f /data/ws/gate.ready", 30));
      check.way("pending write row painted while gated", await fx.shows("Writing out\\.txt", 15));
      check.way("pending edit row painted while gated", await fx.shows("Writing an edit for a\\.zig", 15));
      check.result("out.txt does not exist before gate release", (await fx.box.run("test -e /data/ws/out.txt")).code !== 0);

      await fx.box.run("printf 'go\\n' > /data/ws/gate.fifo");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("LIVE_DONE", 15);
      await fx.look();

      const outText = await fx.box.read("/data/ws/out.txt");
      const aText = await fx.box.read("/data/ws/a.zig");
      check.result("out.txt matches all 140 written lines", outText === WRITE_BODY);
      check.result("a.zig has 24 lines after edit", aText.split("\n").length - 1 === 24);

      const drawn = await fx.screens();
      check.result(
        "recorded screen shows pending write row with +140",
        drawn.some((screen) => screen.includes("Writing out.txt +140")),
      );
      check.result(
        "recorded screen shows pending edit row with +18/-4",
        drawn.some((screen) => screen.includes("Writing an edit for a.zig +18/-4")),
      );
      check.screens(drawn, ["Wrote out.txt +140", "Edited a.zig +18/-4", "LIVE_DONE"]);

      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
            tool write_file
              permission: once
              tool starts
              tool ends
            tool edit_file
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
    },
  },
] satisfies Story[];
