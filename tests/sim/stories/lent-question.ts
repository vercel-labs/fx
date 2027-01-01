// A subagent's permission question, shown and answered on main's screen.
//
//   main's turn is over, and the subagent asks for the person's permission
//   ├── it asks again after each answer, yes or no, for the same tool  LENT-1
//   └── two of them ask: Enter right after the answer to one leaves the
//       other's question open, and a later 1 answers it                 LENT-2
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
}, {
  name: "LENT-2: Enter right after the answer to one subagent leaves the other's question open",
  setup: { mode: "ask" },
  async run(fx, check) {
    fx.model.callsBatch(["one", "two"].map((agent) => ({ tool: "subagent", input: { request: { action: "message", agent, message: "Write a file." } } })));
    for (let n = 0; n < 6; n += 1) fx.model.says("MAIN WAITS");
    for (const name of ["a", "b"]) fx.model.subagentCalls("write_file", write(`${name}.txt`));
    for (let n = 0; n < 2; n += 1) fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask both.");
    const files = async () => (await fx.box.run("ls /data/ws")).out.trim().split(/\s+/).filter(Boolean).length;
    check.way("both asked", await fx.until("trace.approval_requested", 2, 30));
    await fx.until("trace.approval_lent", 1, 10);
    await fx.shows("Apply this change", 10);
    const second = (await fx.screen()).includes("a.txt  ·  Apply this change") ? "b" : "a";
    // One command in the box, so the Enter comes as soon as the other question
    // shows, on a slow machine too.
    const quick = `tmux send-keys -t fx 3; for n in $(seq 100); do tmux capture-pane -p -t fx | grep -q '${second}.txt  ·' && break; sleep 0.01; done; tmux send-keys -t fx Enter`;
    await fx.box.run(quick);
    check.way("the other question is on main's screen", await fx.until("trace.approval_lent", 2, 10));
    check.way("the Enter answered nothing", !(await fx.until("trace.approval_answered", 2, 2)));
    check.result("no file was written", (await files()) === 0);
    await fx.press("1");
    check.way("the later 1 answered it", await fx.until("trace.approval_answered", 2, 10));
    await fx.until("trace.child_finished", 2, 10);
    await fx.look();
    check.result("one file was written", (await files()) === 1);
  },
}] satisfies Story[];
