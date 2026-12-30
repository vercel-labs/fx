// Pressing Esc while a request waits on a 404 model_not_found gives the prompt
// back and drops the open turn without leaving "Cancelling" stuck on screen
// when the cancel marker runs after give-back.
//
//   turn 1 hits 404 model_not_found and user presses Esc, then resends and quits
//   ├── cancel mark deferred until close (deterministic race window)  CANCEL-3
//   └── default cancel mark timing                                    CANCEL-4
import type { Story } from "../run";

const MISSING = "google/gemini-4-neon-unknown";
const missingModel = {
  error: {
    message: "The requested model is not available for this team.",
    type: "model_not_found",
    code: "model_not_found",
  },
};
const PROMPT = "CANCEL404_GIVE_BACK_PROMPT";

const branch = (name: string, deferredMark: boolean): Story => ({
  name,
  setup: {
    mode: "full-access",
    settings: { session_titles: false },
    env: {
      FX_MODEL: MISSING,
      ...(deferredMark ? { FX_TEST_CANCEL_MARK_DEFERRED: "1" } : {}),
    },
  },
  async run(fx, check) {
    fx.model.refuses(404, missingModel);
    fx.model.says("FOLLOWUP_OK");

    await fx.open();
    await fx.type(PROMPT);
    check.way("404 model wait appeared", await fx.shows("The provider rejected this request", 15));

    await fx.press("Escape");
    check.way("first turn finished after Esc", await fx.until("trace.prompt_finish", 1, 15));

    const settled = await fx.shows("Cancelled", 10);
    const afterCancel = await fx.screen();
    check.result(
      "Esc on 404 settled Cancelling to Cancelled and returned prompt to composer",
      settled && !afterCancel.includes("Cancelling") && afterCancel.includes(PROMPT),
    );

    await fx.press("Enter");
    check.way("resent prompt received FOLLOWUP_OK", await fx.shows("FOLLOWUP_OK", 30));
    check.way("second turn finished", await fx.until("trace.prompt_finish", 2, 30));

    await fx.look();
    const screens = await fx.screens();
    const finalScreen = await fx.screen();
    check.result(
      "final screen shows FOLLOWUP_OK with no Cancelling left behind",
      finalScreen.includes("FOLLOWUP_OK") && !finalScreen.includes("Cancelling"),
    );
    check.screens(screens, ["The provider rejected this request", "Cancelled", "FOLLOWUP_OK"]);

    await fx.type("/quit");
    check.way("fx exited cleanly", await fx.box.waitFor("test -e /box/run/ended", 30));
  },
});

export default [
  branch("CANCEL-3: Esc on a 404 with deferred cancel mark settles Cancelling to Cancelled and returns prompt", true),
  branch("CANCEL-4: Esc on a 404 settles Cancelling to Cancelled and returns prompt", false),
] satisfies Story[];
