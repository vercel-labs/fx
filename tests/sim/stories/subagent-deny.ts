// A saved-session deny rule recorded on a subagent's screen applies when that
// subagent runs a matching shell command.
import type { Story } from "../run";

const COMMAND = "touch /data/ws/ran";

export default [
  {
    name: "PERM-9: a saved deny on a subagent screen blocks its shell command",
    setup: { mode: "auto" },
    async run(fx, check) {
      fx.model.calls("subagent", { request: { action: "message", agent: "alpha", message: "Say ready." } });
      fx.model.says("MAIN SPAWNED");
      fx.model.says("MAIN SAW READY");
      fx.model.subagentSays("ALPHA READY");
      fx.model.subagentRuns(COMMAND);
      fx.model.subagentSays("ALPHA DONE");

      await fx.open();
      await fx.type("Start alpha.");
      if (!(await fx.until("trace.prompt_finish", 3, 60))) throw new Error(`alpha did not finish setup:\n${await fx.screen()}`);

      await fx.press("C-x");
      if (!(await fx.shows("enter switch", 30))) throw new Error(`agent list did not open:\n${await fx.screen()}`);
      if (!(await fx.shows("alpha", 30))) throw new Error(`alpha row did not appear:\n${await fx.screen()}`);
      await fx.press("Down");
      await fx.press("Enter");
      if (!(await fx.until("trace.agent_switched", 1, 30))) throw new Error(`did not switch to alpha:\n${await fx.screen()}`);
      if (!(await fx.shows("ALPHA READY", 30))) throw new Error(`alpha screen did not render:\n${await fx.screen()}`);

      await fx.type(`/permissions remember deny shell ${JSON.stringify({ action: "run", command: COMMAND })}`);
      if (!(await fx.shows("Remember deny for this saved session", 30))) throw new Error(`deny confirm prompt did not open:\n${await fx.screen()}`);
      await fx.press("1");
      if (!(await fx.shows("saved-session permission rule updated", 30))) throw new Error(`saved deny notice did not appear:\n${await fx.screen()}`);

      await fx.type("Run the command.");
      if (!(await fx.until("trace.prompt_finish", 4, 60))) throw new Error(`alpha run turn did not finish:\n${await fx.screen()}`);
      await fx.shows("ALPHA DONE", 30);
      await fx.look();

      const exists = (await fx.box.run("test -e /data/ws/ran")).code === 0;
      const switched = fx.all("trace.agent_switched");
      const shellDecisions = fx.all("trace.permission_decision", { tool_name: "shell" });
      const startedShell = fx.all("trace.execution_start", { name: "shell" }).length;

      check.result("the denied command did not create the file", !exists);
      check.way(
        "switched from main to alpha before saving the rule",
        switched.length === 1 && switched[0]!.data.from === "main" && switched[0]!.data.agent !== "main",
      );
      check.way(
        `shell permission decision was policy_denied (got: ${shellDecisions.map((e) => e.data.decision).join(", ") || "none"})`,
        shellDecisions.length === 1 && shellDecisions[0]!.data.decision === "policy_denied",
      );
      check.way(`the shell command did not start (starts=${startedShell})`, startedShell === 0);
      check.way(`fx asked the reviewer ${fx.count("model.review")} times, and should 0 times`, fx.count("model.review") === 0);
      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool subagent
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: stop
          turn ends
        subagent turn
          step 1
            chat saved
            request sent
            model answered: stop
          turn ends
        turn
          step 1
            chat saved
            request sent
            model answered: stop
          turn ends
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: policy_denied
              tool ends
          step 2
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), [
        "Remember deny for this saved session",
        "saved-session permission rule updated",
        "Denied",
        "ALPHA DONE",
      ]);
    },
  },
] satisfies Story[];
