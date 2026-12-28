import type { Story } from "../run";

const story = (id: string, what: string, happens: (fx: Parameters<Story["run"]>[0]) => Promise<void>): Story => ({
  name: `${id}: ${what} loses no message`,
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER");
    await fx.open();
    await fx.type("remember the blue door");
    await fx.shows("FIRST ANSWER");
    // fx can show the end of an answer a moment before it saves it.
    check.way("fx saved the turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
    await fx.look();
    check.way("the model got one request", fx.count("model.request") === 1);

    await happens(fx);
    await fx.cutPower();
    await fx.open("-c");
    const back = await fx.shows("remember the blue door", 30);
    check.result("after a restart, fx shows my message", back);
    check.result("after a restart, fx shows the answer", await fx.shows("FIRST ANSWER", 10));
  },
});

export default [
  story("SAVE-1", "a power cut right after the turn", async () => {}),
  story("SAVE-2", "a disk that is pulled out", async (fx) => {
    await fx.box.unplugDisk();
    await fx.type("are you still there");
    await fx.shows("SECOND ANSWER|rror|failed|could not", 60);
  }),
];
