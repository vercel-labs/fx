// Opus category-based refusal fallback:
//
//   Opus 5.6 refuses twice with a stopDetails refusal category
//   ├── cyber -> jumps straight to Opus 4.8 (never calls 5.5 or 5)   OPUS-1
//   └── bio   -> jumps straight to Opus 5 (never calls 5.5)          OPUS-2
import type { Story } from "../run";

const OPUS_56 = "anthropic/claude-opus-5.6";
const OPUS_55 = "anthropic/claude-opus-5.5";
const OPUS_5 = "anthropic/claude-opus-5";
const OPUS_48 = "anthropic/claude-opus-4.8";
const CHAIN = [OPUS_56, OPUS_55, OPUS_5, OPUS_48];

const cases = [
  {
    name: "OPUS-1: cyber refusal on Opus 5.6 jumps straight to Opus 4.8",
    category: "cyber",
    target: OPUS_48,
    skipped: [OPUS_55, OPUS_5],
    label: "Opus 4.8",
    reply: "OPUS_CYBER_48_OK",
  },
  {
    name: "OPUS-2: bio refusal on Opus 5.6 jumps straight to Opus 5",
    category: "bio",
    target: OPUS_5,
    skipped: [OPUS_55],
    label: "Opus 5",
    reply: "OPUS_BIO_5_OK",
  },
] as const;

export default cases.map((c): Story => ({
  name: c.name,
  setup: {
    env: {
      FX_MODEL: OPUS_56,
      FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:8080/coding-agent/v1/models",
    },
  },
  async run(fx, check) {
    fx.model.models(CHAIN);
    fx.model.filters(2, "main", {
      raw: "refusal",
      providerMetadata: { anthropic: { stopDetails: { type: "refusal", category: c.category } } },
    });
    const gate = "/box/run/opus-fallback-go";
    fx.model.says(c.reply, 0, { after: gate });

    await fx.box.run(`rm -f ${gate}`);
    await fx.open();
    await fx.type("Test category fallback.");
    await fx.until("trace.refusal_fallback", 1, 15);
    await fx.shows("Opus 5\\.6 refused .* trying Opus ", 15);
    await fx.box.run(`touch ${gate}`);
    check.way("the turn finished", await fx.until("trace.prompt_finish", 1, 30));
    await fx.shows(c.reply, 15);
    await fx.look();

    const models = fx.all("model.request", { chat: "main" }).map((r) => r.data.model);
    const fallbacks = fx.all("trace.refusal_fallback");
    const notice = `Opus 5.6 refused this. fx uses ${c.label} for this turn.`;
    const screen = await fx.screen();

    check.result(`reply ${c.reply} is shown`, screen.includes(c.reply));
    check.result(`notice "${notice}" is shown`, screen.replace(/\s+/g, " ").includes(notice));
    check.way(
      `requests are [${OPUS_56}, ${OPUS_56}, ${c.target}] (got [${models.join(", ")}])`,
      models.length === 3 && models[0] === OPUS_56 && models[1] === OPUS_56 && models[2] === c.target,
    );
    check.way(
      `never called ${c.skipped.join(" or ")}`,
      c.skipped.every((m) => !models.includes(m)),
    );
    check.way(
      `logged one refusal_fallback from ${OPUS_56} to ${c.target} (got ${fallbacks.length}: ${fallbacks.map((e) => `${e.data.from}->${e.data.to}`).join(", ")})`,
      fallbacks.length === 1 && fallbacks[0]!.data.from === OPUS_56 && fallbacks[0]!.data.to === c.target,
    );
    check.tree(`
      turn
        step 1
          chat saved
          request sent
          model answered: content-filter
          content filter blocked, sends again
          chat saved
          request sent
          model answered: content-filter
          chat saved
          request sent
          model answered: stop
        turn ends
    `);
    check.screens(
      (await fx.screens()).map((s) => s.replace(/\s+/g, " ")),
      [`Opus 5.6 refused · trying ${c.label}`, notice, c.reply],
    );
  },
}));
