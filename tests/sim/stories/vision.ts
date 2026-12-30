import type { Story } from "../run";

const TEXT_MODEL = "zai/glm-5.2-fast";

export default [
  {
    name: "VIS-1: two batched vision calls overlap in auto mode",
    setup: { mode: "auto", env: { FX_MODEL: TEXT_MODEL } },
    async run(fx, check) {
      await fx.box.run("bun /box/images.ts 2 16");
      fx.model.models([TEXT_MODEL]);
      fx.model.vision(2);
      fx.model.callsBatch([
        { tool: "vision", input: { paths: ["p0.png"], focus: "inspect first" } },
        { tool: "vision", input: { paths: ["p1.png"], focus: "inspect second" } },
      ]);
      fx.model.says("VISION_DONE");
      await fx.open();
      await fx.type("Inspect the two workspace images.");
      const shown = await fx.shows("VISION_DONE", 30);
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.look();

      const vision = fx.all("model.vision");
      const maxInFlight = Math.max(0, ...vision.map((e) => Number(e.data.max ?? 0)));
      const overlapped = vision.length === 2 && vision.every((e) => e.data.overlapped === true);
      check.result("fx showed VISION_DONE", shown);
      check.result(`two vision calls overlapped (count=${vision.length}, max=${maxInFlight})`, overlapped);
      const starts = fx.all("trace.parallel_tool_group_start", { kind: "read_only", count: "2" });
      const finishes = fx.all("trace.parallel_tool_group_finish", { kind: "read_only", count: "2" });
      check.way(`trace logged parallel_tool_group_start kind=read_only count=2 (${starts.length})`, starts.length === 1);
      check.way(`trace logged parallel_tool_group_finish kind=read_only count=2 (${finishes.length})`, finishes.length === 1);
      check.screens(await fx.screens(), ["VISION_DONE"]);
    },
  },
] satisfies Story[];
