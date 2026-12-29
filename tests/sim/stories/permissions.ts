// Who decides if a command runs: a rule, the reviewer, or the person. One story
// for each branch, so together they are the whole tree of this feature.
import type { Fx, Setup } from "../fx";
import type { Story } from "../run";

type Branch = { command: string; setup: Setup; answer?: (fx: Fx) => Promise<unknown>; decision: string; runs: boolean; goesOn?: boolean; reviews: number; screens: string[] };
const branch = (name: string, b: Branch): Story => ({
  name,
  setup: b.setup,
  async run(fx, check) {
    await fx.box.run("cd /data/ws && touch a.log b.log keep.txt; cd /");
    fx.model.runs(b.command);
    fx.model.says("ALL DONE");
    await fx.open();
    await fx.type("Clean up.");
    await b.answer?.(fx);
    await fx.until("trace.prompt_finish", 1, 30);
    await fx.shows(b.screens.at(-1)!, 10);
    await fx.look();

    const left = (await fx.box.run("ls /data/ws")).out.trim().split(/\s+/).join(" ");
    check.result(`files left: ${left}`, left === (b.runs ? "keep.txt" : "a.log b.log keep.txt"));
    check.tree(`
      turn
        step 1
          chat saved
          request sent
          model answered: tool-calls
          tool shell
            permission: ${b.decision}${b.runs ? `
            tool starts` : ""}${b.goesOn === false ? "" : `
            tool ends
        step 2
          chat saved
          request sent
          model answered: stop`}
        turn ends
    `);
    check.way(`fx asked the reviewer ${fx.count("model.review")} times, and should ${b.reviews} times`, fx.count("model.review") === b.reviews);
    check.screens(await fx.screens(), b.screens);
  },
});

const rule: Setup = { mode: "auto", settings: { permission: { bash: { "rm *": "deny" } } } };
const question = (key: string) => async (fx: Fx) => { await fx.shows("Permission needed", 30); await fx.press(key); };

export default [
  branch('PERM-1: the deny rule "rm *" stops "rm a.log" by itself', { command: "rm a.log", setup: rule, decision: "policy_denied", runs: false, reviews: 0, screens: ["Working", "Denied", "ALL DONE"] }),
  branch('PERM-2: the deny rule "rm *" stops "rm *.log" by itself', { command: "rm *.log", setup: rule, decision: "policy_denied", runs: false, reviews: 0, screens: ["Working", "Denied", "ALL DONE"] }),
  branch("PERM-3: with no rule, the reviewer allows a command", { command: "rm a.log b.log", setup: { mode: "auto" }, decision: "once", runs: true, reviews: 1, screens: ["Working", "Ran rm a.log b.log", "ALL DONE"] }),
  branch("PERM-4: the reviewer stops a command once with a reason", { command: "rm a.log b.log", setup: { mode: "auto", reviewerQuotes: "rm a.log b.log", reviewerRationale: "unrequested delete" }, decision: "deny", runs: false, reviews: 1, screens: ["Working", "Held rm a.log b.log · unrequested delete", "ALL DONE"] }),
  branch("PERM-5: the person says yes", { command: "rm a.log b.log", setup: { mode: "ask" }, answer: question("Enter"), decision: "once", runs: true, reviews: 0, screens: ["Permission needed", "Ran rm a.log b.log", "ALL DONE"] }),
  branch("PERM-6: the person cancels with Esc, and the turn ends", { command: "rm a.log b.log", setup: { mode: "ask" }, answer: question("Escape"), decision: "deny", runs: false, goesOn: false, reviews: 0, screens: ["Permission needed", "Cancelled rm a.log b.log"] }),
  branch("PERM-7: the person says no, and the turn goes on", { command: "rm a.log b.log", setup: { mode: "ask" }, answer: question("3"), decision: "deny", runs: false, reviews: 0, screens: ["Permission needed", "Denied rm a.log b.log", "ALL DONE"] }),
];
