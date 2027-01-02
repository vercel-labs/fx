// A subagent's permission question, and the screen it is answered on.
//
//   main's turn is over, and the subagent asks for the person's permission
//   ├── main gave it the task: the question stays on the subagent's own screen
//   │   ├── it asks again after each answer, yes or no, for the same tool  LENT-1
//   │   └── main's line names it, and a message on main answers nothing    LENT-3
//   └── the person gave it the task: main's screen shows the question
//       └── two of them ask: Enter right after the answer to one leaves the
//           other's question open, and a later 1 answers it                LENT-2
import type { Fx } from "../fx";
import type { Story } from "../run";

const write = (path: string) => ({ path, content: "ok\n" });

/// Goes to the agent `down` rows below main in the agent list, or back to main.
/// `nth` counts the switches of the story.
async function goTo(fx: Fx, down: number, from = 0, nth = 1) {
  await fx.press("C-x");
  await fx.shows("enter switch", 10);
  for (let n = from; n !== down; n += n < down ? 1 : -1) await fx.press(n < down ? "Down" : "Up");
  await fx.press("Enter");
  await fx.until("trace.agent_switched", nth, 10);
}

/// The agents of `giveTasks` ask once this file is there.
const BACK = "/box/run/back-on-main";

/// The person types each agent's task on its own screen and goes back to main.
/// Only then do they ask, so the Enter that goes back meets no question.
async function giveTasks(fx: Fx, agents: number) {
  await fx.until("trace.child_finished", agents, 30);
  for (let n = 1; n <= agents; n += 1) {
    await goTo(fx, n, n - 1, n);
    await fx.type("Write a file.");
    await fx.shows("Working", 10);
  }
  await goTo(fx, 0, agents, agents + 1);
  await fx.shows("MAIN WAITS", 10);
  await fx.box.run(`touch ${BACK}`);
}

export default [{
  name: "LENT-1: after an answer on its own screen, the subagent's next question of the same kind asks again",
  setup: { mode: "ask" },
  async run(fx, check) {
    fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "Write the files." } });
    for (let n = 0; n < 6; n += 1) fx.model.says("MAIN WAITS");
    for (const name of ["a", "b", "c"]) fx.model.subagentCalls("write_file", write(`${name}.txt`));
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    await fx.shows("worker needs approval .*↓", 30);
    await goTo(fx, 1);
    for (const [n, key] of ["1", "3", "1"].entries()) {
      check.way(`the worker asked question ${n + 1}`, await fx.until("trace.approval_requested", n + 1, 30));
      check.way(`question ${n + 1} came to its own screen`, await fx.shows(`${"abc"[n]}.txt  ·  Apply this change`, 10));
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
    fx.model.callsBatch(["one", "two"].map((agent) => ({ tool: "subagent", input: { request: { action: "message", agent, message: "Wait for the person." } } })));
    for (let n = 0; n < 6; n += 1) fx.model.says("MAIN WAITS");
    for (let n = 0; n < 2; n += 1) fx.model.subagentSays("READY");
    for (const name of ["a", "b"]) fx.model.subagentCalls("write_file", write(`${name}.txt`), BACK);
    for (let n = 0; n < 2; n += 1) fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Start both.");
    await giveTasks(fx, 2);
    const files = async () => (await fx.box.run("ls /data/ws")).out.trim().split(/\s+/).filter(Boolean).length;
    check.way("both asked", await fx.until("trace.approval_requested", 2, 30));
    await fx.until("trace.approval_lent", 1, 10);
    await fx.shows("Apply this change", 10);
    const second = (await fx.screen()).includes("a.txt  ·  Apply this change") ? "b" : "a";
    await fx.pressThen("3", `${second}.txt  ·`, "Enter");
    check.way("the other question is on main's screen", await fx.until("trace.approval_lent", 2, 10));
    check.way("the Enter answered nothing", !(await fx.until("trace.approval_answered", 2, 2)));
    check.result("no file was written", (await files()) === 0);
    await fx.press("1");
    check.way("the later 1 answered it", await fx.until("trace.approval_answered", 2, 10));
    await fx.until("trace.child_finished", 4, 10);
    await fx.look();
    check.result("one file was written", (await files()) === 1);
  },
}, {
  name: "LENT-3: a question main left unanswered stays on the subagent's own screen, and main's line names it",
  setup: { mode: "ask" },
  async run(fx, check) {
    fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "Write the file." } });
    for (let n = 0; n < 6; n += 1) fx.model.says("MAIN WAITS");
    fx.model.subagentCalls("write_file", write("a.txt"));
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the worker asked", await fx.until("trace.approval_requested", 1, 30));
    check.way("main's line names it", await fx.shows("worker needs approval .*↓", 30));
    // The Enter of a message, and a digit in it, answer nothing.
    await fx.type("1");
    check.way("main's screen never got the question", !(await fx.until("trace.approval_lent", 1, 3)));
    check.way("the message answered nothing", !(await fx.until("trace.approval_answered", 1, 1)));
    await fx.shows("worker needs approval .*↓", 30);
    await fx.press("Down");
    await fx.shows("enter switch", 10);
    await fx.press("Down");
    await fx.press("Enter");
    check.way("the worker's own screen shows it", await fx.shows("a.txt  ·  Apply this change", 10));
    await fx.press("1");
    check.way("the 1 there answered it", await fx.until("trace.approval_answered", 1, 10));
    await fx.until("trace.child_finished", 1, 10);
    await fx.look();
    check.result("the file was written", (await fx.box.run("test -e /data/ws/a.txt")).code === 0);
  },
}] satisfies Story[];
