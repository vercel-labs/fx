import type { Story } from "../run";

const expectedBody = 'line1 "quoted"\nline2 \\slash\\\n';

export default [
  {
    name: "SHELL-1: shell persists multiline quoted output with a plain header and traces format=plain",
    async run(fx, check) {
      await fx.box.write("/data/ws/sample.txt", expectedBody);
      fx.model.runs("cat sample.txt");
      fx.model.says("SHELL_PLAIN_DONE");
      await fx.open();
      await fx.type("Print sample.txt.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("SHELL_PLAIN_DONE", 10);
      check.way("fx saved the turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
      await fx.look();

      const last = await fx.box.run("cd /data/ws && FX_HOME=/data/fx HOME=/data/home FX_SOUND=0 FX_AUTO_UPGRADE=0 /fx/fx session last --json");
      check.way(`session last succeeded (code=${last.code}, out=${last.out.trim().slice(0, 120)})`, last.code === 0);
      const sessionId = last.code === 0 ? (JSON.parse(last.out) as { id?: string }).id ?? "" : "";
      check.way("session last returned a session id", sessionId.length > 0);

      const detail = sessionId
        ? await fx.box.run(`cd /data/ws && FX_HOME=/data/fx HOME=/data/home FX_SOUND=0 FX_AUTO_UPGRADE=0 /fx/fx session --id "${sessionId}" --json`)
        : { out: "", code: 1 };
      check.way(`session --id succeeded (code=${detail.code})`, detail.code === 0);
      const output =
        detail.code === 0
          ? (JSON.parse(detail.out).history?.[0]?.execution?.tool_steps?.[0]?.tool_results?.[0]?.output as string | undefined) ?? ""
          : "";
      const sep = output.indexOf("\noutput:\n");
      const header = sep >= 0 ? output.slice(0, sep) : output;
      const body = sep >= 0 ? output.slice(sep + 9) : "";

      check.result(
        "persisted tool result starts with plain header state=completed exit_code=0 duration_ms= (not JSON)",
        output.startsWith("state=completed exit_code=0 duration_ms=") && !output.startsWith("{") && !header.includes("{"),
      );
      check.result(
        "persisted tool result contains raw literal newline, quote, and backslash after \\noutput:\\n",
        sep >= 0 && body === expectedBody && body.includes("\n") && body.includes('"') && body.includes("\\"),
      );

      const trace = await fx.box.read("/box/run/trace");
      const hasPlainTrace = trace
        .split("\n")
        .some((line) => line.includes("shell_result_format_v1") && line.includes("format=plain state=completed"));
      check.way("trace recorded shell_result_format_v1 with format=plain state=completed", hasPlainTrace);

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
      check.screens(await fx.screens(), ["Working", "SHELL_PLAIN_DONE"]);
    },
  },
] satisfies Story[];
