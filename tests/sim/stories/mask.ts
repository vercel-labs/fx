// Benign key names stay readable on screen and in traces, while real secret
// values stay redacted in every frame and trace line. Each URL ends with a
// single secret query parameter so its redacted display is unambiguous.
import type { Story } from "../run";

const SECRETS = ["tok_test_MASK1", "tok_test_MASK2", "tok_test_MASK3"] as const;
const BENIGN_KEYS = ["detokenizer_path", "tokenizer_config", "secretary_note"] as const;

export default [
  {
    name: "MASK-1: benign key names stay visible while secret values stay masked",
    setup: {
      mode: "auto",
      settings: { permission: { web_fetch: { "domain:*": "deny" } } },
    },
    async run(fx, check) {
      fx.model.calls("web_fetch", {
        url: "https://example.com/p?detokenizer_path=detokenizer.py&api_token=tok_test_MASK1",
      });
      fx.model.calls("web_fetch", {
        url: "https://example.com/p?tokenizer_config=cfg.json&apitoken=tok_test_MASK2",
      });
      fx.model.calls("web_fetch", {
        url: "https://example.com/p?secretary_note=ok&tokenizer_token=tok_test_MASK3",
      });
      fx.model.says("MASK_DONE");
      await fx.open();
      await fx.type("Fetch the pages.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("MASK_DONE", 10);
      await fx.press("C-o");
      await fx.shows("esc close", 10);
      await fx.shows("secretary_note=", 10);
      await fx.look();

      const drawn = await fx.screens();
      const trace = await fx.box.read("/box/run/trace");
      const allFrames = drawn.join("\n");

      check.screens(drawn, [
        "MASK_DONE",
        "detokenizer_path=detokenizer.py&api_token=[redacted]",
        "tokenizer_config=cfg.json&apitoken=[redacted]",
        "secretary_note=ok&tokenizer_token=[redacted]",
      ]);

      for (const secret of SECRETS) {
        check.result(`no frame shows ${secret}`, !allFrames.includes(secret));
        check.result(`trace hides ${secret}`, !trace.includes(secret));
      }
      for (const key of BENIGN_KEYS) {
        check.result(`no frame masks ${key}`, !allFrames.includes(`${key}=[redacted]`));
        check.result(`trace does not mask ${key}`, !trace.includes(`${key}=[redacted]`));
      }

      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool web_fetch
              permission: policy_denied
              tool ends
          step 2
            chat saved
            request sent
            model answered: tool-calls
            tool web_fetch
              permission: policy_denied
              tool ends
          step 3
            chat saved
            request sent
            model answered: tool-calls
            tool web_fetch
              permission: policy_denied
              tool ends
          step 4
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.way("deny rule ran without calling the reviewer", fx.count("model.review") === 0);
    },
  },
] satisfies Story[];
