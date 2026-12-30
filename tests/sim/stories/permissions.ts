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
  {
    name: "PERM-8: a subagent override stays out of settings, and reset drops both screens to ask",
    setup: { mode: "auto", settings: { permission_mode: "auto", yolo_acknowledged: true } },
    async run(fx, check) {
      const readMode = async () => (JSON.parse(await fx.box.read("/data/fx/settings.json")) as { permission_mode?: string }).permission_mode;
      const waitSelected = (n: number) =>
        fx.box.waitFor(`[ "$(grep -cF "interactive_permission_mode_selected" /box/run/trace 2>/dev/null)" -ge ${n} ] 2>/dev/null`, 15);
      const hasFooter = (pane: string, prefix: string) => pane.split("\n").some((line) => line.startsWith(prefix));

      fx.model.calls("subagent", { request: { action: "message", agent: "alpha", message: "Report ready." } });
      fx.model.says("MAIN SENT");
      fx.model.subagentSays("ALPHA READY");
      fx.model.says("MAIN SAW ALPHA");
      await fx.open();
      check.way("main starts in auto mode", await fx.shows("^auto ·", 15));
      await fx.type("Start alpha.");
      check.way("alpha finished and reported to main", (await fx.until("trace.prompt_finish", 3, 30)) && (await fx.shows("MAIN SAW ALPHA", 15)));

      await fx.press("C-x");
      check.way("the agent list shows alpha", (await fx.shows("enter switch", 15)) && (await fx.shows("alpha", 15)));
      await fx.press("Down");
      await fx.press("Enter");
      check.way("switched to alpha", (await fx.until("trace.agent_switched", 1, 15)) && (await fx.shows("ALPHA READY", 15)) && (await fx.shows("^auto ·", 15)));

      await fx.type("/permissions full-access");
      check.way("alpha switched to full access", (await waitSelected(1)) && (await fx.shows("^full access ·", 15)));
      const afterSelect = await readMode();

      await fx.type("/permissions reset");
      check.way("reset completed on alpha", (await waitSelected(2)) && (await fx.shows("permissions reset to ask, session grants cleared", 15)));
      await fx.shows("^ask ·", 3);
      const alphaResetFooter = hasFooter(await fx.screen(), "ask ·");
      const afterReset = await readMode();

      await fx.press("C-x");
      check.way("the agent list reopened", await fx.shows("enter switch", 15));
      await fx.press("Up");
      await fx.press("Enter");
      check.way("switched back to main", (await fx.until("trace.agent_switched", 2, 15)) && (await fx.shows("MAIN SAW ALPHA", 15)));
      await fx.shows("^ask ·", 3);
      const mainResetFooter = hasFooter(await fx.screen(), "ask ·");

      await fx.look();
      const trace = await fx.box.read("/box/run/trace");
      const switches = fx.all("trace.agent_switched");
      const childId = switches[0]?.data.agent;
      const resetEvents = fx.count("trace.permission_reset", { subagent: "true", override_cleared: "true" });
      const resetIdx = trace.indexOf("event=permission_reset ");
      const persistAskIdx = trace.indexOf("interactive_permission_mode_persisted mode=ask");
      const drawn = await fx.screens();
      const alphaResetScreen = drawn.some(
        (s) => s.includes("ALPHA READY") && s.includes("permissions reset to ask, session grants cleared") && hasFooter(s, "ask ·"),
      );

      check.result(`settings.json stayed auto after subagent full-access (got ${afterSelect ?? "missing"})`, afterSelect === "auto");
      check.result(`settings.json changed to ask after subagent reset (got ${afterReset ?? "missing"})`, afterReset === "ask");
      check.result("alpha footer dropped to ask after reset", alphaResetFooter && alphaResetScreen);
      check.result("main footer dropped to ask after reset", mainResetFooter);
      check.way(
        "switched from main to alpha and back to main",
        switches.length === 2 &&
          switches[0]?.data.from === "main" &&
          Boolean(childId) &&
          childId !== "main" &&
          switches[1]?.data.from === childId &&
          switches[1]?.data.agent === "main",
      );
      check.way(`permission_reset traced subagent=true override_cleared=true ${resetEvents} times`, resetEvents === 1);
      check.way(
        "only ask was persisted to settings after reset, never full-access",
        !trace.includes("interactive_permission_mode_persisted mode=full-access") && resetIdx >= 0 && persistAskIdx > resetIdx,
      );
      check.screens(drawn, [
        "MAIN SAW ALPHA",
        "ALPHA READY",
        "full access ·",
        "permissions reset to ask, session grants cleared",
        "ask ·",
        "MAIN SAW ALPHA",
      ]);
    },
  },
];
