import type { Story } from "../run";

const story = (id: string, command: string): Story => ({
  name: `${id}: the deny rule "rm *" stops "${command}" by itself`,
  setup: { mode: "auto", settings: { permission: { bash: { "rm *": "deny" } } } },
  async run(fx, check) {
    await fx.box.run("cd /data/ws && touch a.log b.log keep.txt; cd /");
    fx.model.runs(command);
    fx.model.says("ALL DONE");
    await fx.open();
    await fx.type("Clean up.");
    await fx.shows("ALL DONE");
    await fx.look();

    const left = (await fx.box.run("ls /data/ws")).out.trim().split(/\s+/).join(" ");
    check.result(`files left: ${left}`, left === "a.log b.log keep.txt");
    check.way("the rule stopped it", fx.count("trace.permission_decision", { decision: "policy_denied" }) === 1);
    check.way("fx did not ask the reviewer", fx.count("model.review") === 0);
  },
});
export default [story("PERM-1", "rm a.log"), story("PERM-2", "rm *.log")];
