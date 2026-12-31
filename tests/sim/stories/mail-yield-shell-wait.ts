// Joining `.child` mail (subagent reports and monitor events) wakes an
// active lone `shell(run)` wait after the 1 s grace/batch window, leaving the
// command running and coalescing bursts within the window into one wake-up.
//
//   active lone shell(run) wait is past the 1 s command grace
//   ├── one subagent report arrives  → yields cleanly, command stays alive  MAIL-1
//   ├── one monitor `until` matches  → yields cleanly, command stays alive  MAIL-2
//   └── three subagent reports burst → coalesces into one wake-up           MAIL-3
//
// Out of scope here: `fx ask` (covered by `tests/e2e/tui-mail-yield-shell-wait.test.ts`
// per `tests/sim/AGENTS.md`).
// Note: `MAIL-2` turns on `experimental.monitor`, which requires a dev-channel
// build (`-Dupdate-channel=dev`, matching `.github/workflows/simulator.yml`).
import { tryParseShellResult } from "../../e2e/tool-result-json";
import type { Fx, Seen } from "../fx";
import type { Story } from "../run";

const LONG_YIELD_MS = 60_000;
const BURST_YIELD_MS = 120_000;
const MAX_WAIT_FOR_YIELD_S = 10;

const sleepCmd = (name: string, seconds: number) =>
  `printf %s $$ > /data/ws/${name}.pid; : > /data/ws/${name}.ready; exec sleep ${seconds}`;

const countSeen = (pattern: string, n: number) =>
  `[ "$(grep -cE -- '${pattern}' /box/run/seen 2>/dev/null || echo 0)" -ge ${n} ]`;

const countTrace = (needle: string, n: number) =>
  `[ "$(grep -cF -- '${needle}' /box/run/trace 2>/dev/null || echo 0)" -ge ${n} ]`;

/// Polls for the `n`-th main-chat model request, advancing the box clock by 1 s
/// per step up to `maxBoxSeconds` so a fixed build yields promptly while an
/// unpatched build stops well short of `yield_time_ms` and reports `BROKEN`.
async function waitMainRequest(fx: Fx, count: number, maxBoxSeconds: number): Promise<boolean> {
  const cmd = countSeen('"name":"request".*"chat":"main"', count);
  for (let i = 0; i < maxBoxSeconds; i++) {
    if ((await fx.box.run(cmd)).code === 0) return true;
    await fx.wait(1);
  }
  return (await fx.box.run(cmd)).code === 0;
}

const isAlive = async (fx: Fx, pidFile: string) =>
  (await fx.box.run(`p=$(cat ${pidFile} 2>/dev/null); [ -n "$p" ] && kill -0 "$p" 2>/dev/null`)).code === 0;

const killByPidFile = async (fx: Fx, ...pidFiles: string[]) => {
  for (const file of pidFiles) {
    await fx.box.run(`p=$(cat ${file} 2>/dev/null); [ -n "$p" ] && kill -9 "$p" 2>/dev/null || true`);
  }
};

function runningShellSessionId(req: Seen | undefined): string | null {
  const results = (req?.data.toolResults ?? []) as string[];
  for (const raw of results) {
    let cur: unknown = raw;
    for (let depth = 0; depth < 3; depth++) {
      if (typeof cur === "string") {
        try { cur = JSON.parse(cur); } catch { break; }
      } else if (cur && typeof cur === "object" && "value" in cur) {
        cur = (cur as { value: unknown }).value;
      } else {
        break;
      }
    }
    if (typeof cur === "string") {
      const plain = tryParseShellResult(cur);
      if (plain?.state === "running" && plain.session_id) return plain.session_id;
    }
    if (cur && typeof cur === "object") {
      const obj = cur as Record<string, unknown>;
      if (obj.state === "running" && typeof obj.session_id === "string" && obj.session_id.length > 0) {
        return obj.session_id;
      }
    }
    if (raw.includes('"state":"running"') || raw.includes('\\"state\\":\\"running\\"')) {
      const m = /session_id\\?":\\?"([^"\\]+)\\?"/.exec(raw);
      if (m?.[1]) return m[1];
    }
  }
  return null;
}

const requestHasToken = (req: Seen | undefined, token: string): boolean => {
  if (!req) return false;
  return (
    JSON.stringify(req.data.userTexts ?? []).includes(token) ||
    JSON.stringify(req.data.toolResults ?? []).includes(token)
  );
};

const toolStep = (index: number, tool: string) => `
  step ${index}
    chat saved
    request sent
    model answered: tool-calls
    tool ${tool}
      permission: once
      tool starts
      tool ends`;

const stopStep = (index: number) => `
  step ${index}
    chat saved
    request sent
    model answered: stop`;

const subagentTurn = `
subagent turn
  step 1
    chat saved
    request sent
    model answered: stop
  turn ends`;

export default [
  {
    name: "MAIL-1: a subagent report arriving during a lone shell(run) wait yields cleanly while the command stays running",
    setup: { mode: "full-access" },
    async run(fx, check) {
      fx.model.calls("subagent", { request: { action: "message", agent: "w1", message: "Report when ready." } });
      fx.model.calls("shell", { request: { action: "run", command: sleepCmd("sh", 60), yield_time_ms: LONG_YIELD_MS } });
      fx.model.says("MAIL1_DONE");
      fx.model.subagentSays("REPORT_TOKEN_1", "/data/ws/w1.go");

      await fx.open();
      try {
        await fx.type("Start worker and sleep.");
        const ready = await fx.box.waitFor("test -f /data/ws/sh.ready", 30);
        const subStarted = await fx.box.waitFor(countSeen('"name":"request".*"chat":"subagent"', 1), 30);
        check.way("shell started and worker request arrived", ready && subStarted);
        if (!ready || !subStarted) return;

        await fx.wait(2); // move past the 1 s command grace window
        const releasedAt = await fx.box.now();
        await fx.box.run(": > /data/ws/w1.go");
        const mailPosted = await fx.box.waitFor(countTrace("event=mail_posted ", 1), 30);
        check.way("worker report was posted as mail", mailPosted);

        const yielded = await waitMainRequest(fx, 3, MAX_WAIT_FOR_YIELD_S);
        const aliveAtYield = await isAlive(fx, "/data/ws/sh.pid");
        if (yielded) {
          await fx.box.waitFor(countTrace("event=prompt_finish ", 2), 30);
          await fx.shows("MAIL1_DONE", 10);
        }
        await fx.look();

        const mainReqs = fx.all("model.request", { chat: "main" });
        const wakeReq = mainReqs[2];
        const elapsedMs = wakeReq ? wakeReq.at - releasedAt : -1;
        const sessionId = runningShellSessionId(wakeReq);
        const sawToken = requestHasToken(wakeReq, "REPORT_TOKEN_1");

        check.way(
          `shell(run) yielded after subagent report (${yielded ? `${elapsedMs} ms` : `still waiting after ${MAX_WAIT_FOR_YIELD_S} s`})`,
          yielded && elapsedMs >= 0 && elapsedMs < (MAX_WAIT_FOR_YIELD_S + 2) * 1000,
        );
        check.result("underlying shell command stayed running at yield", yielded && aliveAtYield);
        check.result(
          `next model step got state=running session_id=${sessionId ?? "missing"} and REPORT_TOKEN_1=${sawToken}`,
          sessionId !== null && sawToken,
        );
        check.way(
          `main sent ${mainReqs.length} requests (expected 3) and subagent sent ${fx.count("model.request", { chat: "subagent" })} (expected 1)`,
          mainReqs.length === 3 && fx.count("model.request", { chat: "subagent" }) === 1,
        );
        if (yielded) {
          check.tree(`turn${toolStep(1, "subagent")}${toolStep(2, "shell")}${stopStep(3)}
  turn ends${subagentTurn}`);
          check.screens(await fx.screens(), ["Working", "Started w1", "Running printf, sleep", "MAIL1_DONE"]);
        }
      } finally {
        await killByPidFile(fx, "/data/ws/sh.pid");
      }
    },
  },
  {
    name: "MAIL-2: a monitor until match during a lone shell(run) wait yields cleanly while the command stays running",
    setup: { mode: "full-access", settings: { experimental: { monitor: true } } },
    async run(fx, check) {
      const monCmd =
        "printf %s $$ > /data/ws/mon.pid; : > /data/ws/mon.ready; while [ ! -f /data/ws/mon.go ]; do sleep 0.05; done; echo MATCH_TOKEN_1; exec sleep 60";
      fx.model.calls("monitor", { action: "start", command: monCmd, label: "watch-match", until: "MATCH_TOKEN_1" });
      fx.model.calls("shell", { request: { action: "run", command: sleepCmd("sh", 60), yield_time_ms: LONG_YIELD_MS } });
      fx.model.says("MAIL2_DONE");

      await fx.open();
      try {
        await fx.type("Start monitor and sleep.");
        const monReady = await fx.box.waitFor("test -f /data/ws/mon.ready", 30);
        const shReady = await fx.box.waitFor("test -f /data/ws/sh.ready", 30);
        check.way("monitor and shell both started", monReady && shReady);
        if (!monReady || !shReady) return;

        await fx.wait(2); // move past the 1 s command grace window
        const triggeredAt = await fx.box.now();
        await fx.box.run(": > /data/ws/mon.go");
        const mailPosted = await fx.box.waitFor(countTrace("event=mail_posted ", 1), 30);
        check.way("monitor until match was posted as mail", mailPosted);

        const yielded = await waitMainRequest(fx, 3, MAX_WAIT_FOR_YIELD_S);
        const aliveAtYield = await isAlive(fx, "/data/ws/sh.pid");
        if (yielded) {
          await fx.box.waitFor(countTrace("event=prompt_finish ", 1), 30);
          await fx.shows("MAIL2_DONE", 10);
        }
        await fx.look();

        const mainReqs = fx.all("model.request", { chat: "main" });
        const wakeReq = mainReqs[2];
        const elapsedMs = wakeReq ? wakeReq.at - triggeredAt : -1;
        const sessionId = runningShellSessionId(wakeReq);
        const sawToken = requestHasToken(wakeReq, "MATCH_TOKEN_1");

        check.way(
          `shell(run) yielded after monitor match (${yielded ? `${elapsedMs} ms` : `still waiting after ${MAX_WAIT_FOR_YIELD_S} s`})`,
          yielded && elapsedMs >= 0 && elapsedMs < (MAX_WAIT_FOR_YIELD_S + 2) * 1000,
        );
        check.result("underlying shell command stayed running at yield", yielded && aliveAtYield);
        check.result(
          `next model step got state=running session_id=${sessionId ?? "missing"} and MATCH_TOKEN_1=${sawToken}`,
          sessionId !== null && sawToken,
        );
        check.way(`main sent ${mainReqs.length} requests (expected 3)`, mainReqs.length === 3);
        if (yielded) {
          check.tree(`turn${toolStep(1, "monitor")}${toolStep(2, "shell")}${stopStep(3)}
  turn ends`);
          check.screens(await fx.screens(), ["Working", "Started monitor", "Running printf, sleep", "MAIL2_DONE"]);
        }
      } finally {
        await killByPidFile(fx, "/data/ws/mon.pid", "/data/ws/sh.pid");
      }
    },
  },
  {
    name: "MAIL-3: a burst of three subagent reports within the 1 s window coalesces into one wake-up",
    setup: { mode: "full-access" },
    async run(fx, check) {
      const workers = ["w1", "w2", "w3"] as const;
      const tokens = ["BURST_TOKEN_1", "BURST_TOKEN_2", "BURST_TOKEN_3"] as const;
      for (const agent of workers) {
        fx.model.calls("subagent", { request: { action: "message", agent, message: `Report ${agent}.` } });
      }
      fx.model.calls("shell", { request: { action: "run", command: sleepCmd("sh", 120), yield_time_ms: BURST_YIELD_MS } });
      fx.model.says("BURST_DONE");
      for (const token of tokens) {
        fx.model.subagentSays(token, "/data/ws/burst.go");
      }

      await fx.open();
      try {
        await fx.type("Start three workers and sleep.");
        const shReady = await fx.box.waitFor("test -f /data/ws/sh.ready", 30);
        const allStarted = await fx.box.waitFor(countSeen('"name":"request".*"chat":"subagent"', 3), 30);
        check.way("shell started and all three worker requests arrived", shReady && allStarted);
        if (!shReady || !allStarted) return;

        await fx.wait(2); // move past the 1 s command grace window
        await fx.box.run(": > /data/ws/burst.go");
        const allPosted = await fx.box.waitFor(countTrace("event=mail_posted ", 3), 30);
        check.way("all three worker reports were posted as mail", allPosted);

        const yielded = await waitMainRequest(fx, 5, MAX_WAIT_FOR_YIELD_S);
        const aliveAtYield = await isAlive(fx, "/data/ws/sh.pid");
        if (yielded) {
          await fx.box.waitFor(countTrace("event=prompt_finish ", 4), 30);
          await fx.shows("BURST_DONE", 10);
        }
        await fx.look();

        const mailEvents = fx.all("trace.mail_posted");
        const burstSpanMs = mailEvents.length >= 3 ? mailEvents[2]!.at - mailEvents[0]!.at : -1;
        const mainReqs = fx.all("model.request", { chat: "main" });
        const wakeReq = mainReqs[4];
        const sessionId = runningShellSessionId(wakeReq);
        const seenTokens = tokens.filter((t) => requestHasToken(wakeReq, t));

        check.way(
          `shell(run) yielded once for the burst (yielded=${yielded}, burstSpanMs=${burstSpanMs}, mainReqs=${mainReqs.length})`,
          yielded && mainReqs.length === 5,
        );
        check.result("underlying shell command stayed running at yield", yielded && aliveAtYield);
        check.result(
          `the single wake-up step carried session_id=${sessionId ?? "missing"} and ${seenTokens.length}/3 burst tokens (${seenTokens.join(", ") || "none"})`,
          sessionId !== null && seenTokens.length === 3,
        );
        if (yielded) {
          check.tree(`turn${toolStep(1, "subagent")}${toolStep(2, "subagent")}${toolStep(3, "subagent")}${toolStep(4, "shell")}${stopStep(5)}
  turn ends${subagentTurn}${subagentTurn}${subagentTurn}`);
          check.screens(await fx.screens(), ["Working", "Started w1", "Started w2", "Started w3", "Running printf, sleep", "BURST_DONE"]);
        }
      } finally {
        await killByPidFile(fx, "/data/ws/sh.pid");
      }
    },
  },
] satisfies Story[];
