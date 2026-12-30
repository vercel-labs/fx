// Silent progress turns: an empty stop after a subagent's progress message.
//
//   main receives an empty stop reply
//   ├── pure marked progress message from a subagent
//   │   ├── subagent is still running: ends silently, no "Done.", later report replies  SILENT-1
//   │   └── subagent (report: "never") already finished before main replies: "Done."    SILENT-2
//   └── non-progress turn (final report or user follow-up) after a silent turn: "Done." SILENT-3
import type { Fx } from "../fx";
import type { Story } from "../run";

const PROMPT = "Ask the worker.";
const hasDoneLine = (screen: string) => screen.split("\n").some((l) => l.trim() === "Done.");
const countDoneLines = (screen: string) => screen.split("\n").filter((l) => l.trim() === "Done.").length;

const spawnWorker = (fx: Fx, report?: "never") => {
  fx.model.calls("subagent", {
    request: { action: "message", agent: "worker", message: "Check the tree.", ...(report ? { report } : {}) },
  });
  fx.model.says("MAIN_STARTED");
};

const toParent = (fx: Fx, message: string, gate?: string) => {
  fx.model.subagentCalls("subagent", { request: { action: "message", agent: "parent", message } }, gate);
};

async function savedHistory(fx: Fx, count: number): Promise<{ user: { text: string }; assistant?: string }[]> {
  const findLog = `grep -rl --include='log.jsonl' '${PROMPT}' /data/fx/sessions/v2 2>/dev/null | head -1`;
  const readJson = `FX_HOME=/data/fx FX_DISABLE_KEYCHAIN=1 FX_AUTO_UPGRADE=0 FX_SOUND=0 /fx/fx session --id "$id" --json`;
  const ok = await fx.box.waitFor(
    `log=$(${findLog}); [ -n "$log" ] && id=$(basename "$(dirname "$log")") && n=$(${readJson} 2>/dev/null | bun -e 'const s = JSON.parse(await Bun.stdin.text()); console.log(s.history?.length ?? 0)') && [ "$n" -ge ${count} ]`,
    30,
  );
  const { out } = await fx.box.run(`log=$(${findLog}); id=$(basename "$(dirname "$log")"); ${readJson}`);
  const history = out.trim() ? (JSON.parse(out).history ?? []) : [];
  if (!ok) throw new Error(`expected ${count} saved turns, got ${history.length}: ${out.slice(0, 300)}`);
  return history;
}

const mainWithWorker = `
  turn
    step 1
      chat saved
      request sent
      model answered: tool-calls
      tool subagent
        permission: once
        tool starts
        tool ends
    step 2
      chat saved
      request sent
      model answered: stop
    turn ends
`;

const childProgressThenDone = `
  subagent turn
    step 1
      chat saved
      request sent
      model answered: tool-calls
      tool subagent
        permission: once
        tool starts
        tool ends
    step 2
      chat saved
      request sent
      model answered: stop
    turn ends
`;

const mainOneStep = `
  turn
    step 1
      chat saved
      request sent
      model answered: stop
    turn ends
`;

export default [{
  name: "SILENT-1: a progress message while its subagent runs ends silently, and the final report gets a reply",
  async run(fx, check) {
    spawnWorker(fx);
    toParent(fx, "Halfway through.", "main-idle");
    fx.model.subagentSays("WORKER_DONE", "finish-worker");
    fx.model.empty("main");
    fx.model.says("MAIN_SAW_REPORT");

    await fx.open();
    await fx.type(PROMPT);
    check.way("main finished its first turn", await fx.until("trace.prompt_finish", 1, 30));
    await fx.model.release("main-idle");
    check.way("main finished the progress turn while worker still ran", await fx.until("trace.prompt_finish", 2, 30));
    await fx.model.release("finish-worker");
    check.way("worker finished and main replied to its report", await fx.until("trace.prompt_finish", 4, 30));
    check.way("the final reply drew", await fx.shows("MAIN_SAW_REPORT", 30));
    const history = await savedHistory(fx, 3);
    await fx.look();

    check.result(
      "saved history keeps no assistant text for the silent turn and keeps the final report reply",
      history[0]?.assistant === "MAIN_STARTED" &&
        history[1]?.user.text.includes("Halfway through.") === true &&
        (history[1]?.assistant ?? "") === "" &&
        history[2]?.user.text.includes("WORKER_DONE") === true &&
        history[2]?.assistant === "MAIN_SAW_REPORT",
    );
    check.way("no empty reply nudge ran", fx.count("trace.empty_reply_nudge") === 0);
    check.tree(`${mainWithWorker}${childProgressThenDone}${mainOneStep}${mainOneStep}`);
    const drawn = await fx.screens();
    check.screens(drawn, ["MAIN_STARTED", "Message from worker", "MAIN_SAW_REPORT"]);
    check.way("no screen ever shows Done.", drawn.every((s) => !hasDoneLine(s)));
  },
}, {
  name: "SILENT-2: a progress message whose report-never subagent finishes before main replies keeps Done.",
  async run(fx, check) {
    spawnWorker(fx, "never");
    toParent(fx, "Final note.", "main-idle");
    fx.model.subagentSays("WORKER_DONE_SILENTLY", "finish-worker");
    fx.model.empty("main", "main-reply");

    await fx.open();
    await fx.type(PROMPT);
    check.way("main finished its first turn", await fx.until("trace.prompt_finish", 1, 30));
    await fx.model.release("main-idle");
    check.way(
      "main sent its request for the progress message",
      await fx.box.waitFor('[ "$(grep -F \'"name":"request"\' /box/run/seen 2>/dev/null | grep -cF \'"chat":"main"\')" -ge 3 ]', 30),
    );
    await fx.model.release("finish-worker");
    // `trace.host_quiet` is emitted strictly after `clearBusyLocked` when `quietLocked()` holds.
    check.way(
      "worker finished with no report owed",
      await fx.until("trace.prompt_finish", 2, 30) &&
        await fx.until("trace.child_end", 1, 30) &&
        await fx.until("trace.host_quiet", 1, 30),
    );
    check.way(
      "the footer cleared the working subagent",
      await fx.box.waitFor('! tmux capture-pane -p -t fx | grep -qE "[0-9]+ subagents? working|Waiting on"', 30),
    );
    await fx.model.release("main-reply");
    check.way("main finished the progress turn", await fx.until("trace.prompt_finish", 3, 30));
    check.way("Done. drew on screen", await fx.shows("^[[:space:]]*Done\\.[[:space:]]*$", 30));
    const history = await savedHistory(fx, 2);
    await fx.look();

    check.result(
      "saved history keeps Done. when no subagent work remained",
      history[0]?.assistant === "MAIN_STARTED" &&
        history[1]?.user.text.includes("Final note.") === true &&
        history[1]?.assistant === "Done.",
    );
    check.tree(`${mainWithWorker}${childProgressThenDone}${mainOneStep}`);
    const drawn = await fx.screens();
    check.screens(drawn, ["MAIN_STARTED", "Message from worker", "Done."]);
    check.way("the final screen shows Done.", hasDoneLine(drawn.at(-1) ?? ""));
  },
}, {
  name: "SILENT-3: a final report and a user follow-up still end with Done. on an empty stop",
  async run(fx, check) {
    spawnWorker(fx);
    toParent(fx, "Halfway through.", "main-idle");
    fx.model.subagentSays("WORKER_REPORT", "finish-worker");
    fx.model.empty("main"); // progress message -> silent
    fx.model.empty("main"); // final report -> Done.
    fx.model.empty("main"); // user follow-up -> Done.

    await fx.open();
    await fx.type(PROMPT);
    check.way("main finished its first turn", await fx.until("trace.prompt_finish", 1, 30));
    await fx.model.release("main-idle");
    check.way("main finished the progress turn", await fx.until("trace.prompt_finish", 2, 30));
    await fx.model.release("finish-worker");
    check.way("main finished the report turn", await fx.until("trace.prompt_finish", 4, 30));
    await fx.type("And now?");
    check.way("main finished the user follow-up turn", await fx.until("trace.prompt_finish", 5, 30));
    check.way(
      "both Done. lines drew on screen",
      await fx.box.waitFor('[ "$(tmux capture-pane -p -t fx | grep -cE "^[[:space:]]*Done\\.[[:space:]]*$")" -ge 2 ]', 30),
    );
    const history = await savedHistory(fx, 4);
    await fx.look();

    check.result(
      "only the progress turn saved empty; report and user follow-up saved Done.",
      history[0]?.assistant === "MAIN_STARTED" &&
        (history[1]?.assistant ?? "") === "" &&
        history[2]?.user.text.includes("WORKER_REPORT") === true &&
        history[2]?.assistant === "Done." &&
        history[3]?.user.text === "And now?" &&
        history[3]?.assistant === "Done.",
    );
    check.tree(`${mainWithWorker}${childProgressThenDone}${mainOneStep}${mainOneStep}${mainOneStep}`);
    const drawn = await fx.screens();
    check.screens(drawn, ["MAIN_STARTED", "Message from worker", "Done.", "And now?", "Done."]);
    check.way("the final screen shows two Done. lines", countDoneLines(drawn.at(-1) ?? "") === 2);
  },
}] satisfies Story[];
