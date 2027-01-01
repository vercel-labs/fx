// Shell run_in_background in the terminal UI: a gated command yields while a
// later step runs, and exiting the TUI stops a command left running.
import type { Story } from "../run";

export default [
  {
    name: "BG-1: run_in_background returns while a shell job runs and lets the next step finish",
    async run(fx, check) {
      fx.model.calls("shell", {
        action: "run",
        command:
          "printf '%s\\n' \"$$\" > /data/ws/bg.pid.tmp && mv /data/ws/bg.pid.tmp /data/ws/bg.pid; i=0; while [ $i -lt 1200 ] && [ ! -f /data/ws/go ]; do sleep 0.05; i=$((i+1)); done; echo DONE > /data/ws/bg.done",
        run_in_background: true,
        yield_time_ms: 60000,
      });
      fx.model.runs(
        "i=0; while [ $i -lt 300 ] && [ ! -f /data/ws/bg.pid ]; do sleep 0.05; i=$((i+1)); done; test -f /data/ws/bg.pid && test ! -e /data/ws/bg.done && kill -0 \"$(cat /data/ws/bg.pid)\" && touch /data/ws/step2.ok; touch /data/ws/go",
      );
      fx.model.says("ALL DONE");

      await fx.open();
      await fx.type("Start the background check.");
      const finished = await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("ALL DONE", 10);
      await fx.look();

      const step2Ok = (await fx.box.run("test -f /data/ws/step2.ok")).code === 0;
      const bgDone = step2Ok && (await fx.box.waitFor("test -f /data/ws/bg.done", 15));
      const trace = await fx.box.read("/box/run/trace");
      const dispatches = fx.all("trace.run_dispatch", {
        bg: "true",
        requested_ms: "60000",
        effective_ms: "0",
        deferred: "false",
      });

      check.result("turn finished cleanly", finished);
      check.result("step 2 ran while background job was alive", step2Ok);
      check.result("background job completed after release", bgDone);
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
          step 2
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 3
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.way(`run_dispatch logged bg=true effective_ms=0 once (got ${dispatches.length})`, dispatches.length === 1);
      check.way("no solo yield floor logged", !trace.includes("shell run yield floored"));
      check.screens(await fx.screens(), ["Working", "ALL DONE"]);
    },
  },
  {
    name: "BG-2: exiting the TUI stops a still-running background job",
    async run(fx, check) {
      fx.model.calls("shell", {
        action: "run",
        command:
          "printf '%s\\n' \"$$\" > /data/ws/stay.pid.tmp && mv /data/ws/stay.pid.tmp /data/ws/stay.pid && exec sleep 60; echo DONE > /data/ws/stay.done",
        run_in_background: true,
      });
      fx.model.says("LEFT RUNNING");

      await fx.open();
      await fx.type("Leave a job running.");
      const finished = await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("LEFT RUNNING", 10);
      await fx.look();

      const started = fx.count("trace.execution_start") > 0;
      const hasPid = started && (await fx.box.waitFor("test -f /data/ws/stay.pid", 15));
      const pid = hasPid ? (await fx.box.run("cat /data/ws/stay.pid")).out.trim() : "";
      const validPid = /^[0-9]+$/.test(pid);
      const aliveBefore = validPid && (await fx.box.run(`kill -0 ${pid}`)).code === 0;
      const doneBefore = (await fx.box.run("test -e /data/ws/stay.done")).code === 0;

      const screens = await fx.screens();
      await fx.type("/quit");
      const exited = await fx.shows("FX ENDED 0", 30);
      const deadAfter = validPid && (await fx.box.waitFor(`! kill -0 ${pid}`, 15));
      const doneAfter = (await fx.box.run("test -e /data/ws/stay.done")).code === 0;
      await fx.look();

      const dispatches = fx.all("trace.run_dispatch", {
        bg: "true",
        requested_ms: "30000",
        effective_ms: "0",
        deferred: "false",
      });
      check.result("turn finished and TUI exited cleanly", finished && exited);
      check.result(`background pid ${pid || "(none)"} was alive before /quit`, aliveBefore && !doneBefore);
      check.result(`background pid ${pid || "(none)"} stopped after /quit`, deadAfter && !doneAfter);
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
          step 2
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.way(`run_dispatch logged bg=true effective_ms=0 once (got ${dispatches.length})`, dispatches.length === 1);
      check.screens(screens, ["Working", "LEFT RUNNING"]);
    },
  },
] satisfies Story[];
