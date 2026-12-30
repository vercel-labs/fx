// Background compaction (opt-in: requires -Dasync-compaction=true builds).
//
//   conversation crosses the soft threshold with at least two turns (raw >= 2)
//   └── launches silently in the background, does not block the active turn,
//       and splices the checkpoint in order before post-snapshot turns  ASYNC-1
import type { Story } from "../run";

const MODEL = "google/gemini-sim-async";

function makeFixture(tag: string, fact: string, bytes: number): string {
  let out = `${tag}_START ${fact}\n`;
  let line = 0;
  while (out.length < bytes) {
    out += `${tag}-L${String(line).padStart(4, "0")}-${"x".repeat(220)}\n`;
    line += 1;
  }
  return out.slice(0, bytes);
}

export default [{
  name: "ASYNC-1: background compaction starts silently, does not block the main turn, and splices on the next turn",
  optIn: true,
  setup: {
    noUsage: true,
    env: {
      FX_MODEL: MODEL,
      FX_AUTO_COMPACT_PERCENT: "80",
    },
    settings: { model: MODEL },
  },
  async run(fx, check) {
    // contextWindow=60_000, maxTokens=8_000 -> usable=52_000, compact_at=41_600 (80%), soft=7/8.
    // Two ~70 KB reads plus fixed request overhead land around ~39k tokens, well inside [soft, hard).
    await fx.box.write("/data/ws/f1.txt", makeFixture("F1", "PRE_FACT_ALPHA=7391", 70_000));
    await fx.box.write("/data/ws/f2.txt", makeFixture("F2", "PRE_FACT_BETA=2904", 70_000));

    fx.model.models([{ id: MODEL, contextWindow: 60_000, maxTokens: 8_000, tags: ["tool-use"] }]);
    fx.model.calls("read_file", { path: "f1.txt" });
    fx.model.says("READ_F1_DONE");
    fx.model.calls("read_file", { path: "f2.txt" });
    fx.model.says("READ_F2_DONE");
    fx.model.says("TURN_THREE_UNBLOCKED");
    fx.model.compactionSays(
      "Turn 1\nIn between: Read f1.txt.\nT1: read f1.txt\n\nTurn 2\nIn between: Read f2.txt.\nT2: read f2.txt\n",
      "bg",
    );
    fx.model.says("TURN_FOUR_SPLICED");

    await fx.open();

    await fx.type("read f1.txt");
    const t1Done = await fx.until("trace.prompt_finish", 1, 60);
    await fx.type("read f2.txt");
    const t2Done = await fx.until("trace.prompt_finish", 2, 60);

    await fx.type("post-snapshot marker POST_SNAP_771");
    const t3Done = await fx.until("trace.prompt_finish", 3, 60);
    // On flag-off builds bg_launch never fires; use a bounded wait so they fail as BROKEN, not ERROR.
    const launched = await fx.until("trace.bg_launch", 1, 20);
    const held = launched && await fx.until("model.held", 1, 120);
    await fx.look();
    const doneBeforeRelease = fx.count("trace.bg_done");
    const releaseAbsent = (await fx.box.run("test ! -e /box/run/release-bg")).code === 0;
    const screensBeforeRelease = await fx.screens();
    const showedCompactingBeforeRelease = screensBeforeRelease.some((s) => s.includes("Compacting"));

    await fx.box.write("/box/run/release-bg", "1");
    const bgDone = held && await fx.until("trace.bg_done", 1, 120);

    await fx.type("final check");
    const t4Done = await fx.until("trace.prompt_finish", 4, 60);

    await fx.look();
    const drawn = await fx.screens();
    const mainRequests = fx.all("model.request", { chat: "main" });
    const t4Req = mainRequests.at(-1);
    const launches = fx.count("trace.bg_launch");
    const launchTurn = fx.all("trace.bg_launch")[0]?.data.turn_id;
    const dones = fx.count("trace.bg_done");
    const splices = fx.count("trace.bg_splice");
    const compactingScreens = drawn.filter((s) => s.includes("Compacting")).length;

    check.way("seed turns 1 and 2 finished", t1Done && t2Done);
    check.way(
      `turn 3 finished while bg gate was still held (launched=${launched}, turn=${launchTurn}, held=${held}, doneBeforeRelease=${doneBeforeRelease})`,
      t3Done && launched && launchTurn === "3" && held && releaseAbsent && doneBeforeRelease === 0,
    );
    check.way("no screen showed Compacting before gate release", !showedCompactingBeforeRelease);
    check.way(
      `background compaction ran once (bg_launch=${launches}, bg_done=${dones}, bg_splice=${splices})`,
      launches === 1 && dones === 1 && splices === 1 && bgDone,
    );
    check.way(`zero screens showed Compacting (saw ${compactingScreens})`, compactingScreens === 0);
    check.result(
      `turn 4 carried compacted_conversation and POST_SNAP_771 in order (compacted=${t4Req?.data.compacted}, hasPostSnap=${t4Req?.data.hasPostSnap}, splicedInOrder=${t4Req?.data.splicedInOrder})`,
      t4Done && Boolean(t4Req?.data.compacted && t4Req?.data.hasPostSnap && t4Req?.data.splicedInOrder),
    );
    check.screens(drawn, ["TURN_THREE_UNBLOCKED", "TURN_FOUR_SPLICED"]);
  },
}] satisfies Story[];
