// Cancelling a turn whose active tool row is replaced with "Cancelled" while a
// follow-up prompt is queued must not also append a bare "▪ Cancelled" line
// when the queued turn begins before `finishCancelNotice` runs.
//
//   turn 1 has a running shell; user queues follow-up prompt and presses Esc-Esc
//   ├── cancel mark deferred until turn 1 saves (deterministic race window)  CANCEL-1
//   └── default cancel mark timing                                           CANCEL-2
import type { Story } from "../run";

const RUN_SCRIPT = [
  "#!/bin/sh",
  'touch /data/ws/ready',
  'sleep 60 &',
  "sp=$!",
  'trap \'kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null; exit 143\' TERM INT',
  'wait "$sp"',
].join("\n") + "\n";

const cancelMarkLines = (text: string) =>
  text
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.startsWith("▪ Cancelled"));

const branch = (name: string, deferredMark: boolean): Story => ({
  name,
  setup: {
    mode: "full-access",
    settings: { session_titles: false },
    env: {
      FX_TEST_STEER_YIELD_GRACE_MS: "600000",
      ...(deferredMark ? { FX_TEST_CANCEL_MARK_DEFERRED: "1" } : {}),
    },
  },
  async run(fx, check) {
    await fx.box.write("/data/ws/wait.sh", RUN_SCRIPT);
    await fx.box.run("chmod +x /data/ws/wait.sh");

    fx.model.calls("shell", {
      request: { action: "run", profile: "clean", yield_time_ms: 30_000, command: "sh wait.sh" },
    });
    fx.model.says("FOLLOWUP_DONE");

    await fx.open();
    await fx.type("Start waiting.");
    const started = await fx.box.waitFor("test -f /data/ws/ready", 30);
    check.way("running shell started before queueing follow-up", started);
    check.way("running row appeared on screen", await fx.shows("Running", 15));

    await fx.type("Use the faster model.");
    check.way("queued prompt appeared before Esc-Esc", await fx.shows("Use the faster model.", 15));

    await fx.press("Escape");
    const armed = await fx.shows("esc again to interrupt|esc esc", 10);
    await fx.press("Escape");
    if (!(await fx.shows("Cancelled", 15))) {
      await fx.press("Escape");
    }
    check.way("Escape prompt armed and cancel triggered", armed || (await fx.shows("Cancelled", 15)));

    check.way("follow-up turn printed FOLLOWUP_DONE", await fx.shows("FOLLOWUP_DONE", 30));
    const twoFinishes = await fx.until("trace.prompt_finish", 2, 30);
    check.way("both turns finished", twoFinishes);

    await fx.look();
    const screens = await fx.screens();
    const finalScreen = await fx.screen();
    const finalMarks = cancelMarkLines(finalScreen);
    const worstFrame = screens.reduce<string[]>((best, frame) => {
      const marks = cancelMarkLines(frame);
      return marks.length > best.length ? marks : best;
    }, []);
    const trace = await fx.box.read("/box/run/trace");

    check.result(
      `final screen shows exactly one Cancelled mark and no Cancelling (got ${JSON.stringify(finalMarks)})`,
      finalMarks.length === 1 && finalMarks[0] === "▪ Cancelled · What can fx do differently?" && !finalScreen.includes("Cancelling"),
    );
    check.result(
      `no rendered screen frame shows more than one Cancelled mark (worst=${JSON.stringify(worstFrame)})`,
      worstFrame.length <= 1,
    );
    check.way(
      "turn 1 did not emit a duplicate closed_by_later_turn cancel notice",
      !trace.includes("cancel notice settled turn_id=1 reason=closed_by_later_turn"),
    );
    check.screens(screens, ["Working", "Cancelled", "FOLLOWUP_DONE"]);

    await fx.type("/quit");
    check.way("fx exited cleanly before resume", await fx.box.waitFor("test -e /box/run/ended", 30));
    await fx.open("--resume last");
    check.way("resumed session showed FOLLOWUP_DONE", await fx.shows("FOLLOWUP_DONE", 30));
    const resumedMarks = cancelMarkLines(await fx.screen());
    check.result(
      `resumed screen shows exactly one Cancelled mark (got ${JSON.stringify(resumedMarks)})`,
      resumedMarks.length === 1,
    );
  },
});

export default [
  branch("CANCEL-1: Esc-Esc during a running tool with a queued prompt and deferred cancel mark shows one Cancelled notice", true),
  branch("CANCEL-2: Esc-Esc during a running tool with a queued prompt shows one Cancelled notice", false),
] satisfies Story[];
