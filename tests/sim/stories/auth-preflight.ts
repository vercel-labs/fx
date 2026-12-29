// Mid-turn fx_login preflight stops when auth.json is deleted by hand or
// replaced with another account's v1 login by an older fx.
//
//   mid-turn step after tool call
//   ├── auth.json deleted without fx logout -> stops before step 2       AUTH-1
//   └── auth.json replaced with another v1 login -> pauses, 0 extra send AUTH-2
import type { Story } from "../run";

export default [{
  name: "AUTH-1: manual deletion of auth.json mid-turn stops before step 2",
  setup: { login: true },
  async run(fx, check) {
    fx.model.runs("rm -f /data/fx/auth.json /data/fx/logins.json");
    fx.model.says("MUST_NOT_SEND_DEL");
    await fx.open();
    await fx.type("Delete the login file.");
    const shown = await fx.shows("credential refresh unavailable|MUST_NOT_SEND_DEL", 60);
    await fx.look();
    const screen = await fx.screen();
    check.way("turn reached a visible outcome", shown);
    check.result("shows credential refresh unavailable", screen.includes("credential refresh unavailable"));
    check.result("step 2 was never sent", fx.count("model.request") === 1);
    check.way("reply from step 2 never appeared", !screen.includes("MUST_NOT_SEND_DEL"));
    check.way("preflight refused unavailable", fx.timeline.some((e) => e.log?.includes("outcome=refused_unavailable")));
  },
}, {
  name: "AUTH-2: replacing auth.json with another v1 login mid-turn pauses before step 2",
  setup: { login: true },
  async run(fx, check) {
    const expires_at_ms = (await fx.box.now()) + 10 * 3600 * 1000;
    await fx.box.write("/data/fx/auth.other", JSON.stringify({
      version: 1,
      issuer: "http://127.0.0.1:8080",
      client_id: "test-client",
      access_token: "token-two",
      refresh_token: "refresh-two",
      expires_at_ms,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: "team_other",
    }));
    await fx.box.run("chmod 600 /data/fx/auth.other");
    fx.model.runs("mv -f /data/fx/auth.other /data/fx/auth.json");
    fx.model.says("MUST_NOT_SEND_OLD");
    await fx.open();
    await fx.type("Replace the login file.");
    const shown = await fx.shows("An older fx changed the login|MUST_NOT_SEND_OLD", 60);
    await fx.look();
    const screen = await fx.screen();
    check.way("turn reached a visible outcome", shown);
    check.result("step 2 was never sent", fx.count("model.request") === 1);
    check.way("waits for account confirmation", screen.includes("An older fx changed the login. Confirm your account to continue."));
    check.way("reply from step 2 never appeared", !screen.includes("MUST_NOT_SEND_OLD"));
    check.way("preflight refused old login", fx.timeline.some((e) => e.log?.includes("outcome=refused_old_login")));
  },
}] satisfies Story[];
