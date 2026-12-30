// Live Vercel team switching while a turn is active on AI Gateway (`fx_login`).
//
//   turn 1 is in flight on alpha-team (`team_alpha`)
//   ├── `/provider` -> `vercel` -> `oauth` -> `beta-team` (no busy notice)   TEAM-SWITCH-1
//   │   └── completes before turn 1 ends; turn 2 sends on `team_beta`        TEAM-SWITCH-1
//   └── cross-provider, api-key, and SAML sign-in stay blocked (e2e/unit)
import type { Fx } from "../fx";
import type { Story } from "../run";

const CHANGED = "Changed Vercel team to Beta Team (beta-team).";
const BUSY = "Provider switching is unavailable";
// Matches WARM-2/WARM-10 (agent head-wait is `.patient = true` in gateway/client.zig).
// Longer than 10s so QEMU polling and macOS's 10s hold-step cannot finish turn 1 early.
const HOLD_SECONDS = 120;
const quote = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;

// On macOS, `mac/box.ts` `waitFor` advances up to 10s per miss while `model.ts` holds
// a reply (`clock.hold`), risking expiring the hold or `/v2/teams`. Poll in real time
// on macOS; on Linux keep the polling loop inside the box.
const waitPane = async (fx: Fx, need: string[], reject: string[] = [], seconds = 30): Promise<boolean> => {
  const ok = (p: string) => need.every((t) => p.includes(t)) && reject.every((t) => !p.includes(t)) && !p.includes(BUSY);
  if (process.platform === "darwin") {
    for (const end = Date.now() + seconds * 1000; Date.now() < end; await Bun.sleep(30)) {
      const pane = await fx.screen();
      if (pane.includes(BUSY)) return false;
      if (ok(pane)) return true;
    }
    return false;
  }
  const has = (t: string) => `printf %s "$p" | grep -qF -- ${quote(t)}`;
  const cond = [...need.map(has), ...reject.map((t) => `! ${has(t)}`)].join(" && ");
  return (await fx.box.waitFor(`p=$(tmux capture-pane -p -t fx); { ${cond}; } || ${has(BUSY)}`, seconds)) && ok(await fx.screen());
};

export default [{
  name: "TEAM-SWITCH-1: switching Vercel team during an active turn sends the next turn on the new team",
  setup: { login: true },
  async run(fx, check) {
    fx.model.says("FIRST_DONE", HOLD_SECONDS);
    fx.model.says("SECOND_DONE");
    await fx.open();

    await fx.type("FIRST_PROMPT");
    // `later = false` avoids a 10s macOS virtual-clock step before request #1 lands.
    const req1 = await fx.box.waitFor('[ "$(grep -cF -- \'"name":"request"\' /box/run/seen 2>/dev/null)" -ge 1 ] 2>/dev/null', 30);
    check.way("turn 1 sent request #1 before the switch", req1);

    // Switch while turn 1 awaits response headers (sending a second prompt without an
    // active tool boundary steers and aborts request #1 instead of queueing a second turn).
    // Step through `/provider` like `login-per-team.test.ts` `switchLiveTeam` and WARM-9.
    await fx.type("/provider");
    const opened = await waitPane(fx, ["vercel", "codex"]);
    check.way("provider picker opened while turn 1 was active", opened);

    let teamsLoaded = false, changed = false;
    if (opened) {
      await fx.press("Enter");
      if (await waitPane(fx, ["oauth", "api-key"])) {
        await fx.press("Enter");
        teamsLoaded = await waitPane(fx, ["alpha-team", "beta-team"], ["loading teams..."]);
        if (teamsLoaded) {
          await fx.press("Down");
          await fx.press("Enter");
          changed = await waitPane(fx, [CHANGED]);
        }
      }
    }
    const doneAtSwitch = Number((await fx.box.run('grep -cF -- "event=prompt_finish " /box/run/trace 2>/dev/null || true')).out.trim()) || 0;
    check.way("team list loaded with alpha-team and beta-team", teamsLoaded);
    check.way(`team switched while turn 1 ran (changed=${changed} prompt_finish=${doneAtSwitch})`, changed && doneAtSwitch === 0);

    check.way("turn 1 finished on its own", await fx.until("trace.prompt_finish", 1, HOLD_SECONDS + 60));
    await fx.shows("FIRST_DONE", 30);
    if (!changed) await fx.press("C-u");
    await fx.type("SECOND_PROMPT");
    check.way("turn 2 finished", await fx.until("trace.prompt_finish", 2, 60));
    await fx.shows("SECOND_DONE", 30);
    await fx.look();

    const reqs = fx.all("model.request", { chat: "main" });
    check.result(`sent ${reqs.length} requests: #1 on ${reqs[0]?.data.team || "?"}, #2 on ${reqs[1]?.data.team || "?"}`, reqs.length === 2 && reqs[0]!.data.team === "team_alpha" && reqs[1]!.data.team === "team_beta");
    const drawn = await fx.screens();
    check.screens(drawn, [CHANGED, "FIRST_DONE", "SECOND_DONE"]);
    check.way("provider-busy notice never appeared", drawn.every((s) => !s.includes(BUSY)));
  },
}] satisfies Story[];
