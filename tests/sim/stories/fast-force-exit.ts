// Forced exit (Ctrl+C twice) must not wait the 700 ms cooperative grace when
// a wrapper exits on TERM leaving a descendant that ignores TERM, or when a
// subagent's shell stops alongside monitors.
//
//   4 monitors + 1 subagent running wrapper (exits on TERM) -> child (ignores TERM)
//   ├── user presses Ctrl+C twice while main is idle
//   │   ├── fx exits 0 with background_stops + children_stop < 350 and children_stop < 250   EXIT-1
//   │   └── 0 surviving monitor/wrapper/grandchild processes                            EXIT-1
//   main runs wrapper (exits on TERM) -> child (ignores TERM)
//   └── user presses Ctrl+C twice 80 ms apart
//       └── fx exits 0 with last-shutdown.json total_ms < 350 and 0 survivors           EXIT-2
import { randomBytes } from "node:crypto";
import type { Fx } from "../fx";
import type { Story } from "../run";

// Pure POSIX /bin/sh wrapper (the Linux simulator image omits python3).
// Symlinks sleep under a per-run tagged name so even nested sleep processes
// show the unique tag in `ps -eo pid=,command=`.
const WRAPPER_SH = [
  "#!/bin/sh",
  'pf="$1"',
  'cpf="$2"',
  'tsleep="$3"',
  'tag="$4"',
  'sh -c \'trap "" TERM; printf "%s\\n" "$$" > "$1.t" && mv "$1.t" "$1"; while :; do "$2" 60; done\' "fxsim_${tag}" "$cpf" "$tsleep" &',
  'while [ ! -s "$cpf" ]; do sleep 0.01; done',
  "trap 'exit 0' TERM",
  'printf "%s\\n" "$$" > "$pf.t" && mv "$pf.t" "$pf"',
  'while :; do "$tsleep" 60 & wait "$!"; done',
].join("\n") + "\n";

type ShutdownReport = { total_ms?: number; stages?: Array<{ name: string; step_ms: number }> };

async function prepareWrapper(fx: Fx, tag: string): Promise<string> {
  const tsleep = `/data/ws/.m/sleep_${tag}`;
  await fx.box.run(`mkdir -p /data/ws/.m && ln -sf "$(command -v sleep)" ${tsleep}`);
  await fx.box.write("/data/ws/.m/wrap.sh", WRAPPER_SH);
  await fx.box.run("chmod +x /data/ws/.m/wrap.sh");
  return tsleep;
}

async function collectSurvivors(fx: Fx, pidList: string[], tag: string): Promise<{ byPid: string[]; byTag: string[] }> {
  await fx.box.run("sleep 0.05");
  const byPidRaw = (await fx.box.run(`for p in ${pidList.join(" ")}; do kill -0 "$p" 2>/dev/null && echo "$p"; done || true`)).out.trim();
  const byPid = byPidRaw ? byPidRaw.split(/\s+/).filter(Boolean) : [];
  // Filter ps via bracket-quoted first character so the awk/grep command never matches itself.
  const first = tag[0]!;
  const rest = tag.slice(1);
  const byTagRaw = (await fx.box.run(`ps -eo pid=,command= | grep -E '[${first}]${rest}' | grep -v 'ps -eo' || true`)).out.trim();
  const byTag = byTagRaw ? byTagRaw.split("\n").map((l) => l.trim()).filter(Boolean) : [];
  return { byPid, byTag };
}

async function killSurvivors(fx: Fx, byPid: string[], byTag: string[]): Promise<void> {
  const pids = new Set<string>(byPid);
  for (const line of byTag) {
    const pid = line.split(/\s+/)[0];
    if (pid && /^\d+$/.test(pid)) pids.add(pid);
  }
  if (pids.size > 0) await fx.box.run(`kill -9 ${[...pids].join(" ")} 2>/dev/null || true`);
}

function makeTag(prefix: string): string {
  return `FXSIM_${prefix}_${randomBytes(4).toString("hex")}`;
}

export default [
  {
    name: "EXIT-1: double Ctrl+C with 4 monitors and a subagent wrapper ignoring TERM exits quickly",
    setup: { mode: "full-access", settings: { session_titles: false, experimental: { monitor: true } } },
    async run(fx, check) {
      const tag = makeTag("E1");
      const tsleep = await prepareWrapper(fx, tag);

      fx.model.callsBatch([1, 2, 3, 4].map((i) => ({
        id: `mon${i}`,
        tool: "toolbox",
        input: {
          run: "monitor",
          arguments: {
            action: "start",
            command: `printf '%s\\n' "$$" > /data/ws/.m/m${i}.pid.t && mv /data/ws/.m/m${i}.pid.t /data/ws/.m/m${i}.pid; exec ${tsleep} 600`,
            label: `m${i}`,
          },
        },
      })));
      fx.model.calls("subagent", { request: { action: "message", agent: "w1", message: "work" } });
      fx.model.says("MAIN_IDLE");
      fx.model.calls(
        "shell",
        { request: { action: "run", yield_time_ms: 30_000, command: `exec /bin/sh /data/ws/.m/wrap.sh /data/ws/.m/w1.pid /data/ws/.m/w1c.pid ${tsleep} ${tag}` } },
        undefined,
        { chat: "subagent" },
      );
      fx.model.subagentSays("done");

      await fx.open();
      await fx.type("go");

      const ready = await fx.box.waitFor(
        "test -s /data/ws/.m/m1.pid && test -s /data/ws/.m/m2.pid && test -s /data/ws/.m/m3.pid && test -s /data/ws/.m/m4.pid && test -s /data/ws/.m/w1.pid && test -s /data/ws/.m/w1c.pid",
        30,
      );
      check.way("all 4 monitors and subagent wrapper + grandchild started", ready);
      check.way("main turn reached MAIN_IDLE", await fx.shows("MAIN_IDLE", 30));

      const pidList = (await fx.box.run("cat /data/ws/.m/*.pid | tr '\\n' ' '")).out.trim().split(/\s+/).filter(Boolean);
      await fx.pressTwice("C-c", 0.08);
      check.way("fx exited after double Ctrl+C", await fx.box.waitFor("test -e /box/run/ended && test -s /box/run/code", 30));

      const code = (await fx.box.read("/box/run/code")).trim();
      const rawReport = (await fx.box.run("cat /data/fx/diagnostics/last-shutdown.json 2>/dev/null || echo '{}'")).out;
      const report = JSON.parse(rawReport) as ShutdownReport;
      const totalMs = report.total_ms ?? Number.POSITIVE_INFINITY;
      const bgStopMs = report.stages?.find((s) => s.name === "background_stops")?.step_ms ?? Number.POSITIVE_INFINITY;
      const childrenStopMs = report.stages?.find((s) => s.name === "children_stop")?.step_ms ?? Number.POSITIVE_INFINITY;
      const stopPhaseMs = bgStopMs + childrenStopMs;

      const { byPid, byTag } = await collectSurvivors(fx, pidList, tag);
      const trace = await fx.box.read("/box/run/trace");
      const hitCut = trace.includes("stage_begin name=exit_cut");
      const traceCs = /\[shutdown\] stage name=children_stop step_ms=(\d+) total_ms=(\d+)/.exec(trace);
      const traceNote = traceCs ? `trace children_stop=${traceCs[1]}ms total=${traceCs[2]}ms` : "no trace children_stop";

      check.result(`exit code is 0 (got ${code})`, code === "0");
      check.result(`0 surviving monitor/wrapper/grandchild PIDs (byPid=${byPid.join(",") || "none"} byTag=${byTag.join(" | ") || "none"})`, byPid.length === 0 && byTag.length === 0);
      check.way(`shutdown did not hit exit_cut (${traceNote})`, !hitCut);
      // Bound the stop stages directly: under 1-vCPU QEMU -icount with all-scope
      // tracing, subsequent children_close/session_close fsyncs add ~340 ms of
      // virtual time unrelated to stopping commands (real-clock total < 350 ms
      // is enforced by tests/e2e/tui-interrupt-recovery.test.ts).
      check.result(`stop phase (background_stops + children_stop) < 350 (got ${stopPhaseMs} ms = ${bgStopMs}+${childrenStopMs}, total=${totalMs} ms; ${traceNote})`, stopPhaseMs < 350);
      check.way(`children_stop < 250 (got ${childrenStopMs} ms; ${traceNote})`, childrenStopMs < 250);
      check.way("shutdown did not expire cooperative grace", !trace.includes("termination_grace_expired"));

      await killSurvivors(fx, byPid, byTag);
    },
  },
  {
    name: "EXIT-2: double Ctrl+C on main wrapper exiting on TERM escalates immediately",
    setup: { mode: "full-access", settings: { session_titles: false } },
    async run(fx, check) {
      const tag = makeTag("E2");
      const tsleep = await prepareWrapper(fx, tag);

      fx.model.calls("shell", {
        request: { action: "run", yield_time_ms: 30_000, command: `exec /bin/sh /data/ws/.m/wrap.sh /data/ws/.m/main.pid /data/ws/.m/mainc.pid ${tsleep} ${tag}` },
      });
      fx.model.says("DONE");

      await fx.open();
      await fx.type("go");

      const ready = await fx.box.waitFor("test -s /data/ws/.m/main.pid && test -s /data/ws/.m/mainc.pid", 30);
      check.way("main wrapper and grandchild started", ready);

      const pidList = (await fx.box.run("cat /data/ws/.m/*.pid | tr '\\n' ' '")).out.trim().split(/\s+/).filter(Boolean);
      await fx.pressTwice("C-c", 0.08);
      check.way("fx exited after double Ctrl+C", await fx.box.waitFor("test -e /box/run/ended && test -s /box/run/code", 30));

      const code = (await fx.box.read("/box/run/code")).trim();
      const rawReport = (await fx.box.run("cat /data/fx/diagnostics/last-shutdown.json 2>/dev/null || echo '{}'")).out;
      const report = JSON.parse(rawReport) as ShutdownReport;
      const totalMs = report.total_ms ?? Number.POSITIVE_INFINITY;

      const { byPid, byTag } = await collectSurvivors(fx, pidList, tag);
      const trace = await fx.box.read("/box/run/trace");
      const hitCut = trace.includes("stage_begin name=exit_cut");

      check.result(`exit code is 0 (got ${code})`, code === "0");
      check.result(`0 surviving wrapper/grandchild PIDs (byPid=${byPid.join(",") || "none"} byTag=${byTag.join(" | ") || "none"})`, byPid.length === 0 && byTag.length === 0);
      check.way("shutdown did not hit exit_cut", !hitCut);
      check.way("shutdown did not expire cooperative grace", !trace.includes("termination_grace_expired"));
      check.result(`last-shutdown.json total_ms < 350 (got ${totalMs} ms)`, totalMs < 350);

      await killSurvivors(fx, byPid, byTag);
    },
  },
] satisfies Story[];
