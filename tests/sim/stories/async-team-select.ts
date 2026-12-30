// Selecting a Vercel team while another process holds the sign-in lock runs off
// the input loop, so typing stays responsive and the draft survives completion.
//
//   user picks beta-team in /provider vercel oauth while auth.lock is held
//   └── TYPED_IN_SIM renders before the lock releases; after release,
//       "Changed Vercel team to Beta Team (beta-team)." renders with it intact  TEAM-LOCK-1
import type { Story } from "../run";

const TYPED = "TYPED_IN_SIM";
const PROMPT_TYPED = `┃ ${TYPED}`;
const CHANGED_PREFIX = "Changed Vercel team to Beta Team";
const CHANGED = `${CHANGED_PREFIX} (beta-team).`;
const CHANGED_RE = "Changed Vercel team to Beta Team \\(beta-team\\)\\.";
// Exclusive flock(2) (LOCK_EX = 2 on Linux and macOS). Uses /usr/bin/perl
// because ubuntu-base lacks python3 (image/build.sh adds git/tmux/procps/
// iproute2/bun) and macOS lacks flock(1); both ship perl with flock(2).
const LOCK_SCRIPT = [
  'open my $f, "+<", $ARGV[0] or die $!;',
  "flock($f, 2) or die $!;",
  'open my $r, ">", $ARGV[1] or die $!;',
  'print $r "locked\\n";',
  "close $r;",
  "sleep 600;",
].join("\n") + "\n";

export default [
  {
    name: "TEAM-LOCK-1: typing stays responsive while auth.lock is held during team selection",
    setup: { login: true, env: { FX_TEST_AUTH_LOCK_CONTENTION: "1" } },
    async run(fx, check) {
      const releaseLock = () =>
        fx.box.run(
          'p=$(cat /box/run/lock.pid 2>/dev/null || true); if [ -n "$p" ]; then '
          + 'kill "$p" 2>/dev/null || true; n=0; '
          + 'while kill -0 "$p" 2>/dev/null && [ $n -lt 100 ]; do n=$((n+1)); sleep 0.05; done; '
          + "rm -f /box/run/lock.pid; fi",
        );
      await fx.open();
      await fx.type("/provider vercel oauth");
      const pickerShown = await fx.shows("beta-team", 30);
      await fx.box.write("/box/run/lock.pl", LOCK_SCRIPT);
      let [contended, typedWhileLocked, stillLocked, changedEarly, changed] = [false, false, false, false, false];
      if (pickerShown) {
        try {
          await fx.box.run(
            "rm -f /data/fx/auth-lock-contention /box/run/lock.ready /box/run/lock.pid /box/run/lock.log"
            + " && touch /data/fx/auth.lock && chmod 600 /data/fx/auth.lock"
            + " && (/usr/bin/perl /box/run/lock.pl /data/fx/auth.lock /box/run/lock.ready < /dev/null > /box/run/lock.log 2>&1 & echo $! > /box/run/lock.pid)",
          );
          if (!(await fx.box.waitFor("grep -qx locked /box/run/lock.ready 2>/dev/null", 15))) {
            throw new Error(`lock holder did not acquire auth.lock: ${(await fx.box.run("cat /box/run/lock.log 2>/dev/null || true")).out}`);
          }
          await fx.press("Down");
          await fx.press("Enter");
          contended = await fx.box.waitFor("grep -q contended /data/fx/auth-lock-contention 2>/dev/null", 15);
          await fx.press(`-l ${TYPED}`);
          // Stay below mutation_lock_wait_ms (17 s): box.waitFor on Linux always
          // runs 100x at >= 0.3 s (30 s). Poll via `fx.screen()` so tmux stays in fx.ts.
          for (const end = Date.now() + 10_000; Date.now() < end; await Bun.sleep(200)) {
            if ((await fx.screen()).includes(PROMPT_TYPED)) { typedWhileLocked = true; break; }
          }
          changedEarly = (await fx.screen()).includes(CHANGED_PREFIX);
          stillLocked = (await fx.box.run('p=$(cat /box/run/lock.pid 2>/dev/null); [ -n "$p" ] && kill -0 "$p" 2>/dev/null')).code === 0;
          await releaseLock();
        } finally {
          await releaseLock().catch(() => {});
        }
        changed = await fx.shows(CHANGED_RE, 30);
      }
      const settled = await fx.screen();
      await fx.look();

      const drawn = await fx.screens();
      const firstTyped = drawn.findIndex((s) => s.includes(PROMPT_TYPED));
      const firstChanged = drawn.findIndex((s) => s.includes(CHANGED));
      const keptAfterChange = firstChanged >= 0 && drawn.slice(firstChanged).some((s) => s.includes(CHANGED) && s.includes(PROMPT_TYPED));
      const settledIntact = settled.includes(CHANGED) && settled.includes(PROMPT_TYPED);

      check.way("the team picker showed beta-team and fx hit auth.lock contention", pickerShown && contended);
      check.way(
        `typing rendered while auth.lock was held (typed=${typedWhileLocked}, stillLocked=${stillLocked}, changedEarly=${changedEarly})`,
        typedWhileLocked && stillLocked && !changedEarly,
      );
      check.screens(drawn, [PROMPT_TYPED, CHANGED]);
      check.result(
        `${TYPED} rendered while locked at frame ${firstTyped} before "${CHANGED_PREFIX}" at frame ${firstChanged}`,
        typedWhileLocked && stillLocked && !changedEarly && firstTyped >= 0 && firstChanged > firstTyped,
      );
      check.result(`"${CHANGED}" rendered after release with ${TYPED} intact`, changed && keptAfterChange && settledIntact);
    },
  },
] satisfies Story[];
