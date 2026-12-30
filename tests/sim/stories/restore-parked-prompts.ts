// Restoring a parked prompt awaiting sign-in on Escape or /logout.
//
//   prompt submitted with an expired login; issuer rejects refresh (400 invalid_grant)
//   ├── parked in awaiting_auth; user presses Escape
//   │   └── notice shows, prompt returns to composer, no model request  RESTORE-1
//   └── parked in awaiting_auth; user runs /logout
//       └── notice and logout show, prompt returns, no model request    RESTORE-2
import type { Fx } from "../fx";
import type { Check, Story } from "../run";

const SAVED = "Your prompt is saved.";
const NOTICE = "Your last prompt had not started, so it was not sent.";
const NO_SESSION = "No fx login session found.";
const SIGNED_OUT = "Signed out of fx.";
const SAVED_RE = "Your prompt is saved\\.";
const NOTICE_RE = "Your last prompt had not started, so it was not sent\\.";
const LOGOUT_RE = "No fx login session found\\.|Signed out of fx\\.";

function composer(pane: string): string {
  const rows = pane.split("\n").map((l) => l.trimEnd());
  const end = rows.findLastIndex((l) => l.startsWith("┃"));
  if (end < 0) return "";
  let start = end;
  while (start > 0 && rows[start - 1]!.startsWith("┃")) start -= 1;
  return rows.slice(start, end + 1).join("\n");
}

async function parkAndRestore(fx: Fx, check: Check, prompt: string, logout: boolean): Promise<void> {
  // Expire auth.json before open(): startup loads stored creds without network
  // and starts prompt credential prewarm on the first frame, so expiring after
  // open() can let prewarm cache the still-valid token before submit.
  const auth = JSON.parse(await fx.box.read("/data/fx/auth.json")) as Record<string, unknown>;
  auth.expires_at_ms = 1;
  await fx.box.write("/data/fx/auth.json", JSON.stringify(auth));
  await fx.box.run("chmod 600 /data/fx/auth.json");

  await fx.open();
  await fx.type(prompt);
  const parked = await fx.until("trace.pending_prompt_awaiting_auth", 1, 30);
  const sawSaved = await fx.shows(SAVED_RE, 30);

  if (logout) await fx.type("/logout");
  else await fx.press("Escape");

  const loggedOut = logout ? await fx.shows(LOGOUT_RE, 30) : true;
  const cleared = await fx.until("trace.pending_prompt_cleared", 1, 30);
  const sawNotice = cleared && (await fx.shows(NOTICE_RE, 15));
  if (cleared) {
    for (const end = Date.now() + 15_000; Date.now() < end; await Bun.sleep(100)) {
      if (composer(await fx.screen()) === `┃ ${prompt}`) break;
    }
  }
  await fx.look();

  const drawn = await fx.screens();
  const got = composer(await fx.screen());
  const want = `┃ ${prompt}`;
  const refreshes = fx.count("model.refresh");
  const requests = fx.count("model.request");
  const cancelled = fx.count("trace.pending_prompt_cleared", { reason: "auth_retry_cancelled", phase: "awaiting_auth" });

  check.way("prompt parked in awaiting_auth and saved notice showed", parked && sawSaved && fx.count("trace.pending_prompt_awaiting_auth") === 1);
  check.way(`refresh was attempted (${refreshes})`, refreshes >= 1);
  check.way(`parked prompt cleared via auth_retry_cancelled (${cancelled})`, cleared && cancelled === 1);
  check.way("unsent-prompt notice showed", sawNotice);
  if (logout) check.way("logout reported no session or signed out", loggedOut);
  check.tree("");
  check.result(`no model request sent (${requests})`, requests === 0);
  check.result(`composer holds ${JSON.stringify(want)} (got ${JSON.stringify(got)})`, got === want);
  const logoutLine = drawn.some((s) => s.includes(NO_SESSION)) ? NO_SESSION : SIGNED_OUT;
  check.screens(drawn, logout ? [SAVED, NOTICE, logoutLine] : [SAVED, NOTICE]);
}

export default [
  {
    name: "RESTORE-1: Escape restores a parked prompt awaiting sign-in without sending it",
    setup: { login: true },
    run: (fx, check) => parkAndRestore(fx, check, "PARKED_SIM_ESC", false),
  },
  {
    name: "RESTORE-2: /logout restores a parked prompt awaiting sign-in without sending it",
    setup: { login: true },
    run: (fx, check) => parkAndRestore(fx, check, "PARKED_SIM_LOGOUT", true),
  },
] satisfies Story[];
