// Second-SIGINT escape hatch on a wedged close.
//
//   turn completes and saves
//     └── SIGINT -> closer held -> 2nd SIGINT -> exits 130 quickly, chat resumes   CTRLC-1
import type { Fx } from "../fx";
import type { Story } from "../run";

const fxChildPid = async (fx: Fx): Promise<string> => {
  const { out } = await fx.box.run(
    "pane=$(tmux list-panes -t fx -F '#{pane_pid}'); ps -o pid=,ppid= -A 2>/dev/null || ps -eo pid=,ppid= | awk -v p=\"$pane\" '$2==p {print $1; exit}'",
  );
  // Filter cleanly in JS when ps -A returned all lines.
  const { out: paneOut } = await fx.box.run("tmux list-panes -t fx -F '#{pane_pid}'");
  const pane = paneOut.trim();
  for (const line of out.split("\n")) {
    const parts = line.trim().split(/\s+/);
    if (parts.length === 1 && parts[0] && /^\d+$/.test(parts[0])) return parts[0];
    if (parts.length >= 2 && parts[1] === pane && parts[0]) return parts[0];
  }
  return "";
};

const cleanupAndStop = async (fx: Fx, pid: string, releases: string[]) => {
  const touches = releases.map((p) => `touch ${p}`).join("; ");
  await fx.box.run(`${touches}; [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null && kill -9 "${pid}" 2>/dev/null || true`);
};

export default [
  {
    name: "CTRLC-1: a second Ctrl+C ends a wedged close",
    setup: {
      env: {
        FX_TEST_CLOSER_FINISH_HELD: "/data/ws/closer.held",
        FX_TEST_CLOSER_FINISH_RELEASE: "/data/ws/closer.release",
      },
    },
    async run(fx, check) {
      const token = "WD_SIGINT_TOKEN_41B2";
      fx.model.says(token);
      await fx.open();
      await fx.type("Remember the green lamp.");
      await fx.shows(token);
      check.way("fx saved the turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
      const pid = await fxChildPid(fx);
      check.way("found fx pid under tmux pane", /^\d+$/.test(pid));

      try {
        await fx.box.run(`kill -INT ${pid}`);
        check.way("closer reached the hold after first SIGINT", await fx.box.waitFor("test -e /data/ws/closer.held", 15));

        const before = Date.now();
        await fx.box.run(`kill -INT ${pid}`);
        const ended = await fx.box.waitFor("test -f /box/run/code", 8);
        const elapsed = Date.now() - before;
        check.way(`second SIGINT ended fx within 8 s (${elapsed} ms)`, ended && elapsed < 8_000);
        const code = ended ? (await fx.box.read("/box/run/code")).trim() : "";
        check.result(`fx exited with status 130 (got ${code || "still running"})`, code === "130");
        check.result("no crash report was written", (await fx.box.run("test -e /data/fx/diagnostics/last-crash.jsonl")).code !== 0);
      } finally {
        await cleanupAndStop(fx, pid, ["/data/ws/closer.release"]);
      }

      // Reopen the session to confirm persistence and clear /box/run/code from the expected 130 exit.
      await fx.open("-c");
      check.result("saved reply is back after resume", await fx.shows(token, 30));
    },
  },
] satisfies Story[];
