import type { Story } from "../run";

type PromptPart = Record<string, any>;
type PromptMessage = { role: string; content: PromptPart[] | string };

export default [{
  name: "REPLAY-1: identical vertex thoughtSignature is deduplicated on capture",
  setup: { saveRequests: true, env: { FX_MODEL: "google/gemini-2.5-flash" } },
  async run(fx, check) {
    const sig = "SIG_VERTEX_SIM_ROUNDTRIP";
    await fx.box.write("/data/ws/note.txt", "note line\n");
    fx.model.models(["google/gemini-2.5-flash"]);
    fx.model.calls("read_file", { path: "note.txt" }, {
      googleVertex: { thoughtSignature: sig },
      vertex: { thoughtSignature: sig },
    });
    fx.model.says("REPLAY_DONE");

    await fx.open();
    await fx.type("Read note.txt and reply.");
    await fx.until("trace.prompt_finish", 1, 30);
    await fx.shows("REPLAY_DONE", 15);
    await fx.look();

    const req2 = JSON.parse(await fx.box.read("/box/run/req-2.json")) as { prompt: PromptMessage[] };
    const toolCall = req2.prompt
      .filter((m) => m.role === "assistant")
      .flatMap((m) => (Array.isArray(m.content) ? m.content : []))
      .find((p) => p.type === "tool-call" && p.toolName === "read_file");
    const opts = toolCall?.providerOptions as Record<string, any> | undefined;
    const screen = await fx.screen();

    check.result("reply REPLAY_DONE is shown", screen.includes("REPLAY_DONE"));
    check.result("googleVertex.thoughtSignature is kept verbatim", opts?.googleVertex?.thoughtSignature === sig);
    check.result("duplicate vertex namespace is omitted", opts !== undefined && !Object.prototype.hasOwnProperty.call(opts, "vertex"));
    check.way("model received 2 requests (1 tool-call round)", fx.count("model.request") === 2);
    check.way("exact thoughtSignature string is preserved without extra namespace", toolCall !== undefined && opts?.googleVertex?.thoughtSignature === sig && Object.keys(opts ?? {}).length === 1);
  },
}] satisfies Story[];
