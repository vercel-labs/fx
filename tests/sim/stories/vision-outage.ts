// A parsed HTTP 200 Vision response reporting vision_unavailable must not show
// the service-outage tip as if the Vision transport failed.
import type { Story } from "../run";

const OUTAGE_TIP =
  "Tip: This model doesn’t support OCR, and Vision is unavailable right now. Try switching to a vision-capable model.";

export default [
  {
    name: "VIS-2: parsed HTTP 200 vision_unavailable does not show the outage tip",
    setup: { mode: "auto", env: { FX_MODEL: "zai/glm-5.2-fast" } },
    async run(fx, check) {
      await fx.box.run("bun /box/images.ts 1 16");
      fx.model.models(["zai/glm-5.2-fast", "google/gemini-2.5-flash"]);
      fx.model.calls("vision", { paths: ["p0.png"], focus: "describe the image" });
      fx.model.visionSays(
        JSON.stringify({ images: [{ image_id: 1, status: "failed", error: "vision_unavailable" }] }),
      );
      fx.model.says("VISION_UNAVAILABLE_DONE");

      await fx.open();
      await fx.type("Describe the image file in this folder.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("VISION_UNAVAILABLE_DONE", 10);
      await fx.look();

      const drawn = await fx.screens();
      const showedTip = drawn.some(
        (s) => s.replace(/\s+/g, " ").includes(OUTAGE_TIP) || s.includes("doesn’t support OCR"),
      );
      check.result("no outage tip shown on any screen", !showedTip);
      check.way(
        `1 vision call without transport outage trace (vision=${fx.count("model.vision")}, reqs=${fx.count("model.request")}, unavail=${fx.count("trace.vision_provider_unavailable")}, invalid=${fx.count("trace.vision_provider_response_invalid")})`,
        fx.count("model.vision") === 1 &&
          fx.count("model.request") === 2 &&
          fx.count("trace.vision_provider_unavailable") === 0 &&
          fx.count("trace.vision_provider_response_invalid") === 0,
      );
      check.screens(drawn, ["Couldn't inspect images", "VISION_UNAVAILABLE_DONE"]);
    },
  },
] satisfies Story[];
