import type { Story } from "../run";

export default [
  {
    name: "FT-1: a model that still sends for_edit and edit_range gets a plain refusal, and the file stays",
    setup: { mode: "auto" },
    async run(fx, check) {
      await fx.box.run("printf 'alpha\\nbeta\\n' > /data/ws/notes.txt");
      fx.model.calls("read_file", { path: "notes.txt", start_line: 1, line_count: 2, for_edit: true });
      fx.model.calls("edit_file", { path: "notes.txt", old_string: "beta", new_string: "BETA", edit_range: `v1:2:1:${"0".repeat(64)}` });
      fx.model.says("EDIT_DONE");
      await fx.open();
      await fx.type("Edit notes.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("EDIT_DONE", 10);
      check.way("fx saved the turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
      await fx.look();
      const has = async (pattern: string) => (await fx.box.run(`grep -rqE -- '${pattern}' /data/fx/sessions 2>/dev/null`)).code === 0;
      check.way("the model got three requests", fx.count("model.request") === 3);
      check.result("read_file names for_edit as a field it does not take", await has("read_file has no field ..for_edit"));
      check.result("no edit_range token was handed out", !(await has("<edit_range>v1:")));
      check.result("edit_file names edit_range as a field it does not take", await has("edit_file has no field ..edit_range"));
      check.result("the file is unchanged", (await fx.box.run("cat /data/ws/notes.txt")).out.trim() === "alpha\nbeta");
    },
  },
] satisfies Story[];
