// A subagent's permission question, shown and answered on main's screen.
//
//   main's turn is over, and the subagent asks for the person's permission
//   └── it asks again after each answer, yes or no, for the same tool  LENT-1
import type { Story } from "../run";

const write = (path: string) => ({ path, content: "ok\n" });

export default [{
  name: "LENT-1: after an answer on main's screen, the subagent's next question of the same kind asks again",
  setup: { mode: "ask" },
  async run(fx, check) {
    fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "Write the files." } });
    for (let n = 0; n < 6; n += 1) fx.model.says("MAIN WAITS");
    for (const name of ["a", "b", "c"]) fx.model.subagentCalls("write_file", write(`${name}.txt`));
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    for (const [n, key] of ["1", "3", "1"].entries()) {
      check.way(`question ${n + 1} came to main's screen`, await fx.until("trace.approval_lent", n + 1, 30));
      await fx.shows(`${"abc"[n]}.txt  ·  Apply this change`, 10);
      await fx.press(key);
      check.way(`the person answered question ${n + 1}`, await fx.until("trace.approval_answered", n + 1, 10));
    }
    await fx.until("trace.child_finished", 1, 10);
    await fx.look();
    const left = (await fx.box.run("ls /data/ws")).out.trim().split(/\s+/).join(" ");
    check.result(`files written: ${left}`, left === "a.txt c.txt");
  },
}] satisfies Story[];
