// A Trojan-Source model reply shows explicit bidi formatting controls
// (U+202A..U+202E, U+2066..U+2069) as visible \u{xxxx} escapes on screen and
// keeps &#x202e; literal, while plain directional-mark entities (U+061C,
// U+200E, U+200F) still decode.
import type { Story } from "../run";

const REPLY = [
  "trojan /*\u202e} \u2066if (ok)\u2069 */",
  "html&#x202e;h ent&#x200f;m dec&#8207;k lrm&#x200e;a alm&#x061c;b BIDI_DONE",
].join("\n");

export default [
  {
    name: "BIDI-1: Trojan-Source bidi formatting controls render as escapes while directional-mark entities decode",
    async run(fx, check) {
      fx.model.says(REPLY);
      await fx.open();
      await fx.type("Show the snippet.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("BIDI_DONE", 10);
      await fx.look();

      const drawn = await fx.screens();
      const allFrames = drawn.join("\n");

      check.screens(drawn, [
        "\\u{202e}",
        "\\u{2066}",
        "\\u{2069}",
        "html&#x202e;h",
        "BIDI_DONE",
      ]);

      for (const raw of ["\u202e", "\u2066", "\u2069"]) {
        check.result(`no frame shows raw U+${raw.codePointAt(0)!.toString(16)}`, !allFrames.includes(raw));
      }
      for (const literal of ["&#x200f;", "&#8207;", "&#x200e;", "&#x061c;"]) {
        check.result(`no frame shows literal ${literal}`, !allFrames.includes(literal));
      }

      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.way("the model got one request", fx.count("model.request") === 1);
    },
  },
] satisfies Story[];
