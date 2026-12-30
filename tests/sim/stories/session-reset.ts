// Deferred session reset while a turn is active.
//
//   /new runs while a shell command is still stopping
//   └── Esc cancels the pending switch and keeps the old session  RESET-1
import type { Story } from "../run";

export default [{
  name: "RESET-1: Esc cancels /new while a running tool is still stopping",
  async run(fx, check) {
    fx.model.runs("trap '' TERM; touch /data/ws/ready; sleep 5");
    fx.model.says("STILL IN OLD CHAT");
    await fx.open();
    await fx.type("Start the check.");
    check.way("the slow command started", await fx.box.waitFor("test -e /data/ws/ready", 30));
    await fx.box.run("tmux send-keys -t fx -l '/new'; sleep 0.3; tmux send-keys -t fx Enter Escape");
    // Wait without stepping the box clock so Esc fires inside the SIGTERM grace window.
    check.way("the first turn ended", await fx.box.waitFor("grep -qF 'event=prompt_finish ' /box/run/trace", 15));
    await fx.type("Are you still there?");
    check.way("the follow-up turn ended", await fx.until("trace.prompt_finish", 2, 30));
    await fx.shows("STILL IN OLD CHAT", 30);
    await fx.box.waitFor("grep -rl 'STILL IN OLD CHAT' /data/fx/sessions 2>/dev/null | grep -q .", 15);
    await fx.look();

    const cancelled = fx.all("trace.live_session_transition_cancelled", { reason: "escape" });
    const finishes = fx.all("trace.prompt_finish");
    check.way(
      `fx cancelled the pending switch on Esc ${cancelled.length} time(s) before turn 1 ended`,
      cancelled.length === 1 && finishes.length === 2 && cancelled[0]!.at <= finishes[0]!.at,
    );
    const opened = Number((await fx.box.run("grep -cF 'action=Open ' /box/run/trace")).out.trim());
    check.way(`fx opened 1 session (saw ${opened})`, opened === 1);
    const sameFile = (await fx.box.run("f=$(grep -rl 'STILL IN OLD CHAT' /data/fx/sessions 2>/dev/null | head -1); [ -n \"$f\" ] && grep -qF 'Start the check.' \"$f\"")).code === 0;
    check.result("both turns are saved in the same session file", sameFile);
    const last = await fx.screen();
    check.result("the old prompt and follow-up answer both show", last.includes("Start the check.") && last.includes("STILL IN OLD CHAT"));
    check.tree(`
      turn
        step 1
          chat saved
          request sent
          model answered: tool-calls
          tool shell
            permission: once
            tool starts
        turn ends
      turn
        step 1
          chat saved
          request sent
          model answered: stop
        turn ends
    `);
    check.screens(await fx.screens(), [
      "Start the check.",
      "Session change cancelled. Continuing in the old session.",
      "STILL IN OLD CHAT",
    ]);
  },
}] satisfies Story[];
