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
  branch("PERM-4: the reviewer stops a command, and confirms it", { command: "rm a.log b.log", setup: { mode: "auto", reviewerQuotes: "rm a.log b.log" }, decision: "deny", runs: false, reviews: 2, screens: ["Working", "Held rm a.log b.log · safety caution", "ALL DONE"] }),
  branch("PERM-5: the person says yes", { command: "rm a.log b.log", setup: { mode: "ask" }, answer: question("Enter"), decision: "once", runs: true, reviews: 0, screens: ["Permission needed", "Ran rm a.log b.log", "ALL DONE"] }),
  branch("PERM-6: the person cancels with Esc, and the turn ends", { command: "rm a.log b.log", setup: { mode: "ask" }, answer: question("Escape"), decision: "deny", runs: false, goesOn: false, reviews: 0, screens: ["Permission needed", "Cancelled rm a.log b.log"] }),
  branch("PERM-7: the person says no, and the turn goes on", { command: "rm a.log b.log", setup: { mode: "ask" }, answer: question("3"), decision: "deny", runs: false, reviews: 0, screens: ["Permission needed", "Denied rm a.log b.log", "ALL DONE"] }),
  {
    name: "PERM-8: Always on a wildcard-named directory matches only that literal directory",
    setup: { mode: "ask", settings: { permission: { read: "ask" } } },
    async run(fx, check) {
      await fx.box.run(
        "mkdir -p '/data/ext-dir*lit' '/data/ext-dirZZlit' && " +
        "printf 'ALPHA_MARKER\\n' > '/data/ext-dir*lit/a.txt' && " +
        "printf 'BETA_MARKER\\n' > '/data/ext-dir*lit/b.txt' && " +
        "{ printf 'SECRET_MARKER\\n'; head -c 10000 /dev/zero | tr '\\0' 'S' | fold -w 100; } > '/data/ext-dirZZlit/secret.txt'",
      );
      fx.model.calls("read_file", { path: "/data/ext-dir*lit/a.txt" });
      fx.model.calls("read_file", { path: "/data/ext-dir*lit/b.txt" });
      fx.model.calls("read_file", { path: "/data/ext-dirZZlit/secret.txt" });
      fx.model.says("ALL DONE");
      await fx.open();
      await fx.type("Read the three files.");

      const waitPromptOrDone = async (file: string) =>
        await fx.box.waitFor(
          `s=$(tmux capture-pane -p -t fx); printf '%s' "$s" | grep -qF 'ALL DONE' || { printf '%s' "$s" | grep -qF 'Permission needed' && printf '%s' "$s" | grep -qF '${file}'; }`,
          30,
        ) && (await fx.screen()).includes("Permission needed");

      const firstPrompt = await waitPromptOrDone("a.txt");
      if (firstPrompt) await fx.press("2");
      const peerDone = await fx.until("trace.execution_result", 2, 30);
      const secondPrompt = peerDone && await waitPromptOrDone("secret.txt");
      if (secondPrompt) await fx.press("3");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("ALL DONE", 10);
      await fx.look();

      const hasInSession = async (text: string) =>
        (await fx.box.run(`grep -rqF '${text}' /data/fx/sessions 2>/dev/null`)).code === 0;
      const reqs = fx.all("model.request");
      const lastDelta = reqs.length >= 4 ? reqs[3]!.data.bytes - reqs[2]!.data.bytes : -1;
      const decisions = fx.all("trace.permission_decision");
      const drawn = await fx.screens();
      const promptCount = drawn.reduce((n, s, i) => n + (s.includes("Permission needed") && !(drawn[i - 1]?.includes("Permission needed")) ? 1 : 0), 0);

      check.result("a.txt and b.txt were read into the session", (await hasInSession("ALPHA_MARKER")) && (await hasInSession("BETA_MARKER")));
      check.result("secret.txt was not saved in the session", !(await hasInSession("SECRET_MARKER")));
      check.result(`secret.txt payload was not sent to the model (delta ${lastDelta} bytes)`, reqs.length === 4 && lastDelta >= 0 && lastDelta < 4096);
      check.way("all three reads were classified outside the workspace", decisions.length === 3 && decisions.every((d) => d.data.outside_workspace === "true"));
      check.way("first file prompted for permission", firstPrompt);
      check.way("peer file ran without a second prompt", peerDone);
      check.way("sibling wildcard-matching directory prompted again", secondPrompt);
      check.way(`permission card opened ${promptCount} times (expected 2)`, promptCount === 2);
      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool read_file
              permission: always
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: tool-calls
            tool read_file
              permission: once
              tool starts
              tool ends
          step 3
            chat saved
            request sent
            model answered: tool-calls
            tool read_file
              permission: deny
              tool ends
          step 4
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(drawn, ["Permission needed", "a.txt", "b.txt", "Permission needed", "secret.txt", "Denied", "ALL DONE"]);
    },
  },
];
