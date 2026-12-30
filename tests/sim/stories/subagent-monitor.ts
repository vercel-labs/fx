// A subagent that watches CI with a check every ten minutes.
//
//   a subagent starts a monitor in the task main gave it
//   ├── a check that changed wakes the subagent, and main hears nothing   SUBMON-1
//   ├── a power cut: main's session opens again, and the check goes on    SUBMON-1
//   ├── the check that ends the monitor: main hears once                  SUBMON-1
//   └── main stops the subagent: no check runs again, much later         SUBMON-2
import type { Fx } from "../fx";
import type { Story } from "../run";

const setup = { settings: { experimental: { monitor: true } } };
const CHECK = "echo check >> /data/ws/checks; cat /data/ws/ci";
const setCi = (fx: Fx, state: string) => fx.box.run(`echo ${state} > /data/ws/ci`);
const checks = async (fx: Fx) => Number((await fx.box.run("wc -l < /data/ws/checks")).out.trim());
// Past one check, with the time it takes.
const ROUND = 620;

const askWatcher = (fx: Fx) => {
  fx.model.calls("subagent", { request: { action: "message", agent: "watcher", message: "Watch CI every ten minutes." } });
  fx.model.says("MAIN ASKED");
  fx.model.says("MAIN HEARD START");
  fx.model.subagentCalls("toolbox", { run: "monitor", arguments: { action: "start", every: "10m", command: CHECK, until: "^green$", label: "ci" } });
  fx.model.subagentSays("WATCHING");
};

// The log names a subagent only on a turn its parent started, so the turn an
// event started reads as a turn; the requests above say whose it was.
const turn = `
  turn
    step 1
      chat saved
      request sent
      model answered: stop
    turn ends
`;

export default [{
  name: "SUBMON-1: a subagent's scheduled check wakes only the subagent, goes on after a power cut, and main hears of its end",
  setup,
  async run(fx, check) {
    await setCi(fx, "waiting");
    askWatcher(fx);
    fx.model.subagentSays("CI RUNS");
    await fx.open();
    await fx.type("Have CI watched.");
    check.way("main asked, the subagent started, main heard", await fx.until("trace.prompt_finish", 3, 60));
    await setCi(fx, "running");
    await fx.wait(ROUND);
    check.way("the changed check woke the subagent", await fx.until("trace.prompt_finish", 4, 60));
    await fx.look();
    check.result("main sent no request for it", fx.count("model.request", { chat: "main" }) === 3 && fx.count("model.request", { chat: "subagent" }) === 3);

    // fx does not force the monitor record to disk, main's neither: a cut in
    // the seconds after a check can run that check again.
    await fx.box.run("sync");
    await fx.cutPower();
    fx.model.says("MAIN HEARD GREEN");
    fx.model.subagentSays("CI IS GREEN");
    const before = await checks(fx);
    await fx.open("-c");
    check.way("the subagent's monitor started again with main's session", await fx.until("trace.restored", 1, 60));
    await setCi(fx, "green");
    await fx.wait(ROUND);
    check.way("the subagent, then main, answered", await fx.until("trace.prompt_finish", 2, 60));
    await fx.wait(2 * ROUND);
    await fx.look();
    check.result("one more check ran, and none after it was green", (await checks(fx)) === before + 1);
    check.result("one request each", fx.count("model.request", { chat: "main" }) === 1 && fx.count("model.request", { chat: "subagent" }) === 1);
    check.tree(`${turn}${turn}`);
    check.screens(await fx.screens(), ["session resumed", "watcher finished", "MAIN HEARD GREEN"]);
  },
}, {
  name: "SUBMON-2: main's stop of a subagent ends its scheduled check for good",
  setup,
  async run(fx, check) {
    await setCi(fx, "waiting");
    askWatcher(fx);
    fx.model.calls("subagent", { request: { action: "stop", agent: "watcher" } });
    fx.model.says("MAIN STOPPED IT");
    await fx.open();
    await fx.type("Have CI watched.");
    check.way("main asked, the subagent started, main heard", await fx.until("trace.prompt_finish", 3, 60));
    await fx.type("Stop the watcher.");
    check.way("main stopped it", await fx.until("trace.prompt_finish", 4, 60));
    const before = await checks(fx);
    await setCi(fx, "running");
    await fx.wait(3 * ROUND);
    await fx.look();
    check.result("no check ran in the next half hour", (await checks(fx)) === before);
    check.result("no request went out in the next half hour", fx.count("model.request", { chat: "main" }) === 5 && fx.count("model.request", { chat: "subagent" }) === 2);
    check.result("no record is left", (await fx.box.run("ls /data/fx/monitors/*.json 2>/dev/null | wc -l")).out.trim() === "0");
    check.screens(await fx.screens(), ["watcher finished", "MAIN STOPPED IT"]);
  },
}] satisfies Story[];
