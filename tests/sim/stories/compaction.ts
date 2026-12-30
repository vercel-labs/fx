// Token estimation with encrypted reasoning payloads:
//
//   model returns encrypted reasoning below the 80% auto-compact threshold
//   ├── next step in the same turn stays calibrated and does not compact   COMP-1
//   └── resuming with -c keeps the calibrated anchor and does not compact  COMP-2
import type { Fx, Setup } from "../fx";
import type { Story } from "../run";

const MODEL = "openai/sim-compact";
// 60,000 window minus 8,000 max output = 52,000 usable; 80% compacts at 41,600.
const setup: Setup = { env: { FX_MODEL: MODEL, FX_AUTO_COMPACT_PERCENT: "80" } };
const catalog = [{ id: MODEL, contextWindow: 60_000, maxTokens: 8_000, tags: ["tool-use", "reasoning"] }];

async function writeFixtures(fx: Fx) {
  // 128-byte lines with 7 letters + 1 space (4 bytes/token). Two 50 KB files plus
  // the system prompt bring the request near 31,000 tokens without truncation.
  await fx.box.run(
    `bun -e 'const fs=require("fs"),line="abcdefg ".repeat(15)+"abcdefg\\n";` +
    `fs.writeFileSync("/data/ws/a.txt",line.repeat(400));` +
    `fs.writeFileSync("/data/ws/b.txt",line.repeat(400));` +
    `fs.writeFileSync("/data/ws/small.txt","small ok\\n");'`,
  );
}

const readStep = (n: number) => `
  step ${n}
    chat saved
    request sent
    model answered: tool-calls
    tool read_file
      permission: once
      tool starts
      tool ends`;

export default [{
  name: "COMP-1: encrypted reasoning does not trigger early compaction",
  setup,
  async run(fx, check) {
    await writeFixtures(fx);
    fx.model.models(catalog);
    fx.model.calls("read_file", { path: "a.txt" }, undefined, { inputTokens: 4_000 });
    fx.model.calls("read_file", { path: "b.txt" }, undefined, { inputTokens: 17_000 });
    fx.model.calls("read_file", { path: "small.txt" }, undefined, { inputTokens: 31_316, encryptedReasoningBytes: 54_000 });
    fx.model.says("ALL DONE", 0, { inputTokens: 31_450 });
    await fx.open();
    check.way("the model catalog loaded", await fx.until("trace.model_catalog_load", 1, 30));
    await fx.type("Read the files.");
    check.way("the turn finished", await fx.until("trace.prompt_finish", 1, 60));
    await fx.shows("ALL DONE|NO MORE ANSWERS", 10);
    await fx.look();

    const reqs = fx.all("model.request");
    const decisions = fx.all("trace.decision");
    const step4 = decisions[3];
    const est = Number(step4?.data.estimated_tokens);
    check.result(
      `fx sent ${reqs.length} requests (${reqs.filter((r) => r.data.summary).length} summary, ${reqs.filter((r) => r.data.compacted).length} compacted)`,
      reqs.length === 4 && reqs.every((r) => !r.data.summary && !r.data.compacted),
    );
    check.way("the fourth request carried the encrypted reasoning", reqs[3]?.data.opaque === true);
    check.way(
      `step 4 decision was ${step4?.data.decision ?? "?"} with estimated_tokens=${est} (prior=${step4?.data.prior_input_tokens ?? "?"}, compact_at=${step4?.data.compact_at_tokens ?? "?"})`,
      decisions.length === 4 && decisions.every((d) => d.data.decision === "no_op") && est >= 31_316 && est <= 35_000 && step4?.data.prior_input_tokens === "31316" && step4?.data.compact_at_tokens === "41600",
    );
    check.way(`no compaction was installed (${fx.count("trace.installed")})`, fx.count("trace.installed") === 0);
    check.tree(`
      turn${readStep(1).replaceAll("\n", "\n      ")}${readStep(2).replaceAll("\n", "\n      ")}${readStep(3).replaceAll("\n", "\n      ")}
        step 4
          chat saved
          request sent
          model answered: stop
        turn ends
    `);
    const drawn = await fx.screens();
    check.screens(drawn, ["ALL DONE"]);
    check.way("no screen showed Compacting", drawn.every((s) => !s.includes("Compacting")));
  },
}, {
  name: "COMP-2: resuming with -c after encrypted reasoning keeps the calibrated estimate",
  setup,
  async run(fx, check) {
    await writeFixtures(fx);
    fx.model.models(catalog);
    fx.model.calls("read_file", { path: "a.txt" }, undefined, { inputTokens: 4_000 });
    fx.model.calls("read_file", { path: "b.txt" }, undefined, { inputTokens: 17_000 });
    fx.model.says("TURN ONE DONE", 0, { inputTokens: 31_316, encryptedReasoningBytes: 54_000 });
    await fx.open();
    check.way("the model catalog loaded", await fx.until("trace.model_catalog_load", 1, 30));
    await fx.type("Read the files.");
    check.way("the first turn finished", await fx.until("trace.prompt_finish", 1, 60));
    check.way("the first turn was saved", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
    await fx.shows("TURN ONE DONE", 10);
    await fx.type("/quit");
    check.way("fx closed cleanly", await fx.shows("FX ENDED 0", 30));

    fx.model.says("TURN TWO DONE", 0, { inputTokens: 31_450 });
    await fx.open("-c");
    check.way("the model catalog loaded after resume", await fx.until("trace.model_catalog_load", 1, 30));
    await fx.shows("TURN ONE DONE", 30);
    await fx.type("Continue.");
    check.way("the resumed turn finished", await fx.until("trace.prompt_finish", 1, 60));
    await fx.shows("TURN TWO DONE|NO MORE ANSWERS", 10);
    await fx.look();

    const reqs = fx.all("model.request");
    const decisions = fx.all("trace.decision");
    const first = decisions[0];
    const est = Number(first?.data.estimated_tokens);
    check.result(
      `resumed turn sent ${reqs.length} ${reqs.length === 1 ? "request" : "requests"} (${reqs.filter((r) => r.data.summary).length} summary, ${reqs.filter((r) => r.data.compacted).length} compacted)`,
      reqs.length === 1 && !reqs[0]?.data.summary && !reqs[0]?.data.compacted,
    );
    check.way("the resumed request carried the encrypted reasoning", reqs[0]?.data.opaque === true);
    check.way(
      `resumed decision was ${first?.data.decision ?? "?"} with estimated_tokens=${est} (prior=${first?.data.prior_input_tokens ?? "?"}, compact_at=${first?.data.compact_at_tokens ?? "?"})`,
      decisions.length === 1 && first?.data.decision === "no_op" && est >= 31_316 && est <= 35_000 && first?.data.prior_input_tokens === "31316" && first?.data.compact_at_tokens === "41600",
    );
    check.way(`no compaction was installed (${fx.count("trace.installed")})`, fx.count("trace.installed") === 0);
    check.tree(`
      turn
        step 1
          chat saved
          request sent
          model answered: stop
        turn ends
    `);
    const drawn = await fx.screens();
    check.screens(drawn, ["TURN TWO DONE"]);
    check.way("no screen showed Compacting", drawn.every((s) => !s.includes("Compacting")));
  },
}] satisfies Story[];
