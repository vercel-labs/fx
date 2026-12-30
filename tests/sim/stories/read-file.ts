import type { Story } from "../run";

export default [
  {
    name: "READ-1: reading past the 10 MiB cap reports the cap instead of end of file",
    async run(fx, check) {
      // 10,240 lines of 1,024 bytes = 10 MiB, plus 10 extra lines past the cap.
      await fx.box.run(
        `bun -e 'const fs=require("fs");const b=Buffer.alloc(10*1024*1024+10*1024,"x");for(let o=1023;o<b.length;o+=1024)b[o]=10;fs.writeFileSync("/data/ws/huge.txt",b);'`,
      );
      fx.model.calls("read_file", { path: "huge.txt", start_line: 10241, line_count: 50 });
      fx.model.says("READ_DONE");
      await fx.open();
      await fx.type("Read huge.txt from line 10241.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("READ_DONE", 10);
      check.way("fx saved the turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
      await fx.look();

      const has = async (needle: string) =>
        (await fx.box.run(`grep -rFq -- "${needle}" /data/fx/sessions 2>/dev/null`)).code === 0;
      check.way("the model got two requests", fx.count("model.request") === 2);
      check.way("read_file started and finished once", fx.count("trace.execution_start") === 1 && fx.count("trace.execution_result") === 1);
      check.way("fx saved the tool result", await has("start_line 10241"));
      check.result("reports only the first 10 MiB were read", await has("fx read only the first 10 MiB"));
      check.result("suggests sed -n for the requested range", await has("sed -n '10241,10290p'"));
      check.result("does not claim beyond end of file or total lines", !(await has("beyond end of file")) && !(await has("total lines")));
    },
  },
] satisfies Story[];
