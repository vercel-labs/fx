// Sending a follow-up prompt right after Ctrl-C must wait for the cancelled
// turn to finish committing so the next request still carries both the stopped
// user prompt and its <turn_aborted> marker in order.
//
//   turn 1 waits on a held model response; user sends Ctrl-C then immediately sends "ok"
//   └── req-2 carries "Hold this response.", "<turn_aborted>", and "ok" in order   CGATE-1
import type { Story } from "../run";

type PromptMessage = { role?: string; content?: unknown };

const messageText = (content: unknown): string => {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((entry) => {
      if (!entry || typeof entry !== "object") return "";
      const part = entry as { type?: unknown; text?: unknown };
      return part.type === "text" && typeof part.text === "string" ? part.text : "";
    })
    .join("\n");
};

export default [
  {
    name: "CGATE-1: prompt right after Ctrl-C receives the stopped turn and turn_aborted",
    setup: { saveRequests: true, settings: { session_titles: false } },
    async run(fx, check) {
      // Hold for 120 s (matching WARM-2) so macOS virtual-clock steps of up to
      // 10 s while an answer is held cannot complete turn 1 before Ctrl-C.
      fx.model.says("WAIT", 120);
      fx.model.says("OK_AFTER");

      await fx.open();
      await fx.type("Hold this response.");

      // Poll with later=false so the box clock stays real-time until request 1 arrives.
      const sawReq1 = await fx.box.waitFor(`grep -qF -- '"name":"request"' /box/run/seen 2>/dev/null`, 30);
      const sawWorking = await fx.shows("Working", 30);
      check.way("first model request arrived and Working appeared before Ctrl-C", sawReq1 && sawWorking);

      await fx.press("C-c");
      await fx.type("ok");

      // Post-cancel budgets exceed the 120 s hold plus real-time margin because
      // an aborted model hold keeps the macOS clock-held marker set until elapsed.
      const sawDone = await fx.shows("OK_AFTER", 180);
      const sawFinishes = await fx.box.waitFor(
        `[ "$(grep -cF -- 'event=prompt_finish ' /box/run/trace 2>/dev/null)" -ge 2 ] 2>/dev/null`,
        180,
      );
      check.way("follow-up reply appeared and both turns finished", sawDone && sawFinishes);

      await fx.look();
      const reqCount = fx.count("model.request");
      check.way(`model received 2 requests (got ${reqCount})`, reqCount === 2);

      const rawReq2 = reqCount >= 2 ? await fx.box.read("/box/run/req-2.json") : "";
      let conversation = "";
      if (rawReq2) {
        const parsed = JSON.parse(rawReq2) as { prompt?: PromptMessage[] };
        conversation = (parsed.prompt ?? [])
          .filter((msg) => msg.role !== "system")
          .map((msg) => messageText(msg.content))
          .join("\n");
      }

      const holdPrompt = "Hold this response.";
      const abortTag = "<turn_aborted>";
      const holdAt = conversation.indexOf(holdPrompt);
      const abortedAt = holdAt >= 0 ? conversation.indexOf(abortTag, holdAt + holdPrompt.length) : -1;
      const afterAborted = abortedAt >= 0 ? conversation.slice(abortedAt + abortTag.length) : "";
      const okAfterAborted = /\bok\b/.test(afterAborted);

      check.result(
        `req-2 carries "${holdPrompt}", "${abortTag}", and "ok" in order (holdAt=${holdAt}, abortedAt=${abortedAt}, okAfter=${okAfterAborted}, rawHasAbort=${rawReq2.includes(abortTag)})`,
        holdAt >= 0 && abortedAt > holdAt && okAfterAborted,
      );
      check.way(
        "req-2 did not record the follow-up as user_steering",
        rawReq2 !== "" && !rawReq2.includes("<user_steering>"),
      );

      const screens = await fx.screens();
      const finalScreen = await fx.screen();
      check.result("follow-up reply OK_AFTER is visible on the final screen", finalScreen.includes("OK_AFTER"));
      check.result("cancelled first reply WAIT never appeared on screen", !screens.some((frame) => frame.includes("WAIT")));
      check.screens(screens, ["Working", "OK_AFTER"]);
    },
  },
] satisfies Story[];
