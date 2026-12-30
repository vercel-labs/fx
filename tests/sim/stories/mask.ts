// Benign key names stay readable on screen and in traces, while real secret
// values stay redacted in every frame and trace line. Each URL ends with a
// single secret query parameter so its redacted display is unambiguous.
import type { Story } from "../run";

const SECRETS = ["tok_test_MASK1", "tok_test_MASK2", "tok_test_MASK3"] as const;
const BENIGN_KEYS = ["detokenizer_path", "tokenizer_config", "secretary_note"] as const;
const JWT_HEADER = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9";
const JWT_SIG = "sigCanarySimMask299";
const JWT_CANARIES = [JWT_HEADER, JWT_SIG] as const;
const JWT_REDACTED = "bad jwt [redacted] keep app.v1.release";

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
  {
    name: "MASK-2: provider error masks standalone JWT across frames, saved log, and trace",
    async run(fx, check) {
      // 401 rotated prior-key path is covered in tests/e2e/auth-refresh.test.ts; tests/sim's fake issuer does not script multi-step token rotation.
      const jwt = `${JWT_HEADER}.eyJzdWIiOiJ1c2VyXzEyMyJ9.${JWT_SIG}`;
      fx.model.refuses(400, {
        error: { type: "invalid_request_error", message: `bad jwt ${jwt} keep app.v1.release` },
      });
      await fx.open();
      await fx.type("Check status.");
      check.way("provider error notice appeared", await fx.shows("app\\.v1\\.release", 30));
      check.way("rejection wait status appeared", await fx.shows("The provider rejected this request", 30));
      await fx.press("Escape");
      check.way("Esc ended the rejected turn", await fx.until("trace.prompt_finish", 1, 30));
      check.way("session saved the interrupted turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
      await fx.look();

      const drawn = await fx.screens();
      const allFrames = drawn.join("\n");
      const trace = await fx.box.read("/box/run/trace");
      const logPaths = (await fx.box.run("find /data/fx/sessions -name 'log.jsonl' 2>/dev/null | sort")).out
        .split("\n")
        .map((line) => line.trim())
        .filter(Boolean);
      let savedLogs = "";
      for (const path of logPaths) savedLogs += `${await fx.box.read(path)}\n`;

      check.screens(drawn, [JWT_REDACTED, "The provider rejected this request"]);
      check.result("saved session log exists", logPaths.length > 0);
      check.result("saved session log keeps redacted error", savedLogs.includes(JWT_REDACTED));
      check.result("drawn frames keep app.v1.release", allFrames.includes("app.v1.release"));
      check.result("trace is non-empty", trace.length > 0);
      for (const canary of JWT_CANARIES) {
        check.result(`no frame shows ${canary}`, !allFrames.includes(canary));
        check.result(`saved session hides ${canary}`, !savedLogs.includes(canary));
        check.result(`trace hides ${canary}`, !trace.includes(canary));
      }

      check.tree(`
        turn
          step 1
            chat saved
            request sent
            needs the user
            cancelled
          turn ends
      `);
      check.way("model received one request and refused with 400", fx.count("model.request") === 1 && fx.count("model.refused", { status: 400 }) === 1);
    },
  },
] satisfies Story[];
