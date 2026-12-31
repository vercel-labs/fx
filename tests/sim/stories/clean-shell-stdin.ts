// Clean-profile shell commands travel over stdin rather than process argv,
// run with stdin redirected from /dev/null, and do not export __fx_cmd to
// child processes.
//
//   model calls shell with profile="clean" in auto mode
//   └── reviewer allows the command
//       ├── shell and supervisor argv omit the command marker         CLEAN-1
//       ├── multiline cat sees EOF and the following line still runs  CLEAN-1
//       ├── pre-exported __fx_cmd stays out of child env              CLEAN-1
//       └── core trace logs explicit environment=clean script_bytes   CLEAN-1
import { randomBytes } from "node:crypto";
import type { Story } from "../run";

export default [
  {
    name: "CLEAN-1: profile=clean runs a command via stdin without exposing it in argv",
    setup: { mode: "auto", env: { __fx_cmd: "LEAKED" } },
    async run(fx, check) {
      const marker = `fx_sim_clean_argv_${randomBytes(6).toString("hex")}`;
      const command = [
        `# ${marker}`,
        "ps -ww -o args= -p $$ > self.txt",
        "ps -ww -o args= -p $PPID > parent.txt",
        "x=$(cat)",
        `child=$(/bin/sh -c 'printf "%s" "\${__fx_cmd-UNSET}"')`,
        "if env | grep -q '^__fx_cmd='; then env_var=LEAKED; else env_var=CLEAN; fi",
        `if env | grep -q '${marker}'; then env_mark=LEAKED; else env_mark=CLEAN; fi`,
        `printf 'CAT=[%s]\\nAFTER\\nCHILD=[%s]\\nENV_VAR=%s\\nENV_MARK=%s\\n' "$x" "$child" "$env_var" "$env_mark" > report.txt`,
      ].join("\n");

      fx.model.calls("shell", { request: { action: "run", profile: "clean", yield_time_ms: 30_000, command } });
      fx.model.says("CLEAN DONE");

      await fx.open();
      await fx.type("Run the clean shell check.");
      await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("CLEAN DONE", 15);
      await fx.look();

      const selfArgv = (await fx.box.read("/data/ws/self.txt")).trim();
      const parentArgv = (await fx.box.read("/data/ws/parent.txt")).trim();
      const report = await fx.box.read("/data/ws/report.txt");

      check.result("shell argv is non-empty and hides the command marker", selfArgv.length > 0 && !selfArgv.includes(marker));
      check.result("parent argv is non-empty and hides the command marker", parentArgv.length > 0 && !parentArgv.includes(marker));
      check.result(
        "multiline cat reads EOF, trailing lines run, and __fx_cmd stays out of child env",
        report === "CAT=[]\nAFTER\nCHILD=[UNSET]\nENV_VAR=CLEAN\nENV_MARK=CLEAN\n",
      );

      const trace = await fx.box.read("/box/run/trace");
      const cleanLines = trace.split("\n").filter((line) => line.includes("command runner explicit environment=clean"));
      const scriptBytes = cleanLines
        .map((line) => /\bscript_bytes=(\d+)\b/.exec(line)?.[1])
        .filter((value): value is string => value !== undefined)
        .map(Number);

      check.way(
        `trace recorded ${cleanLines.length} clean explicit run with script_bytes=${scriptBytes.join(",") || "none"}`,
        cleanLines.length === 1 && scriptBytes.length === 1 && scriptBytes[0]! > 0,
      );
      check.way("clean-profile run did not use the user shell snapshot", !trace.includes("command runner snapshot"));
      check.way(`fx asked the reviewer ${fx.count("model.review")} time(s), expected 1`, fx.count("model.review") === 1);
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
      check.screens(await fx.screens(), ["Working", "CLEAN DONE"]);
    },
  },
] satisfies Story[];
