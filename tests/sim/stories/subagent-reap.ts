// Subagent slots are reaped as work runs, leaving at most one settled slot at rest.
import type { Story } from "../run";

const count = 5;

export default [{
  name: "REAP-1: completed and closed subagent slots are reaped as work runs",
  async run(fx, check) {
    for (let i = 0; i < count; i++) {
      fx.model.calls("subagent", { request: { action: "message", agent: "w", message: `work ${i}` } });
      fx.model.subagentSays(`CHILD DONE ${i}`);
      fx.model.calls("subagent", { request: { action: "wait" } });
      fx.model.calls("subagent", { request: { action: "close", agent: "w" } });
    }
    fx.model.says("ALL REAP DONE");
    await fx.open();
    await fx.type("Run five sequential workers.");
    check.way("all turns finished", await fx.until("trace.prompt_finish", count + 1, 60));
    await fx.shows("ALL REAP DONE", 10);
    await fx.until("trace.slot_reaped", count - 1, 2);
    await fx.look();

    const childReqs = fx.count("model.request", { chat: "subagent" });
    const closes = fx.count("trace.close");
    check.result(`${childReqs} subagent requests completed and ${closes} closed`, childReqs === count && closes === count);
    const reaped = fx.all("trace.slot_reaped");
    const unique = new Set(reaped.map((e) => e.data.child_id).filter(Boolean));
    check.way(
      `reaped ${reaped.length} slots (${unique.size} distinct child_id), expected >= ${count - 1}`,
      reaped.length >= count - 1 && unique.size === reaped.length,
    );
    check.screens(await fx.screens(), ["w finished", "ALL REAP DONE"]);
  },
}] satisfies Story[];
