import type { Story } from "../run";

const TINY_PNG_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";

export default [
  {
    name: "VDENY-1: permission.vision deny rejects attached image before sending any request",
    setup: {
      mode: "auto",
      settings: { permission: { vision: "deny" } },
      env: { FX_MODEL: "text-only" },
    },
    async run(fx, check) {
      await fx.box.run(
        `bun -e 'require("fs").writeFileSync("/data/ws/tiny.png", Buffer.from("${TINY_PNG_B64}", "base64"));'`,
      );
      fx.model.models(["text-only"]);
      fx.model.says("SHOULD_NOT_SEND");
      await fx.open();
      await fx.type("Read tiny.png.");
      await fx.shows("without vision fallback|required vision tool call missing|SHOULD_NOT_SEND", 30);
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.look();

      const drawn = await fx.screens();
      check.way("no model request was sent", fx.count("model.request") === 0);
      check.screens(drawn, ["Image prompts are unavailable for the selected model without vision fallback"]);
      check.result("does not force vision tool", !drawn.some((s) => s.includes("required vision tool call missing")));
    },
  },
] satisfies Story[];
