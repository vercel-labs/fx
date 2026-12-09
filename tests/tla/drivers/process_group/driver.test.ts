// Drives the built fx along tests/tla/process_group/ProcessGroup.tla. Each
// run starts fx with a custom connection whose sign-in helper starts a child
// in the helper's own process group and then waits, sends one ending signal
// while the helper runs, and maps what it sees to the spec: who handled each
// signal when fx started, the signal sent, how fx ended, and whether the
// helper or its child still runs. TLC must confirm that the spec can reach
// that state. A helper or child left running is a state the spec cannot
// reach (NoGroupAfterEnd), so such a run fails.
//
// The spec's "int" stands for SIGINT and SIGTERM, which `fx ask` and the
// terminal UI handle themselves, and its "hup" for SIGHUP, which `fx ask`
// leaves at its default and the terminal UI handles. A closed terminal
// window sends the terminal UI SIGHUP. `fx mod add` handles none of them,
// and its git runs in a group of its own too: a fake ssh stalls the clone
// and starts a child of its own.
import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createConfiguredProviderFixture as fixture } from "../../../e2e/fixtures/chat-completions";
import { TmuxSession, tmuxAvailable, answeredToolRun } from "../../../e2e/tmux-helpers";
import { fxChildEnv } from "../../../evals/eval-helpers";
import { fxBin, outDir, runTlc, TLA_ROOT } from "../lib/tlc";

type Handler = "dfl" | "ign" | "fx";
type SpecSignal = "int" | "hup";
type Ending = SpecSignal | "exit";
type Mode = "ask" | "ask-nohup" | "tui" | "mod-add";
type Case = {
  name: string;
  mode: Mode;
  send: "SIGINT" | "SIGTERM" | "SIGHUP" | "close";
  start: Record<SpecSignal, Handler>;
  sent: SpecSignal;
  ending: Ending;
};
type Observation = { ending: Ending | "running"; left: boolean };

const FX = fxBin();
// TLC searches the whole model to reject a state, which takes about two minutes.
const TLC_TIMEOUT_MS = 300_000;

const cases: Case[] = [
  { name: "ask-hup", mode: "ask", send: "SIGHUP", start: { int: "fx", hup: "dfl" }, sent: "hup", ending: "hup" },
  { name: "ask-int", mode: "ask", send: "SIGINT", start: { int: "fx", hup: "dfl" }, sent: "int", ending: "int" },
  { name: "ask-term", mode: "ask", send: "SIGTERM", start: { int: "fx", hup: "dfl" }, sent: "int", ending: "int" },
  { name: "ask-nohup", mode: "ask-nohup", send: "SIGHUP", start: { int: "fx", hup: "ign" }, sent: "hup", ending: "exit" },
  { name: "tui-term", mode: "tui", send: "SIGTERM", start: { int: "fx", hup: "fx" }, sent: "int", ending: "int" },
  { name: "tui-hup", mode: "tui", send: "SIGHUP", start: { int: "fx", hup: "fx" }, sent: "hup", ending: "hup" },
  { name: "tui-close", mode: "tui", send: "close", start: { int: "fx", hup: "fx" }, sent: "hup", ending: "hup" },
  { name: "mod-add-int", mode: "mod-add", send: "SIGINT", start: { int: "dfl", hup: "dfl" }, sent: "int", ending: "int" },
  { name: "mod-add-term", mode: "mod-add", send: "SIGTERM", start: { int: "dfl", hup: "dfl" }, sent: "int", ending: "int" },
  { name: "mod-add-hup", mode: "mod-add", send: "SIGHUP", start: { int: "dfl", hup: "dfl" }, sent: "hup", ending: "hup" },
];

/** The pids whose parent is `pid`. */
function childPids(pid: number): number[] {
  // pgrep exits 1 for no child; any other failure throws.
  const out = answeredToolRun(spawnSync("pgrep", ["-P", String(pid)], { encoding: "utf8", timeout: 10_000 }), `pgrep -P ${pid}`).stdout ?? "";
  return out.split("\n").map(line => Number(line.trim())).filter(value => Number.isInteger(value) && value > 0);
}

/** Whether `pid` runs; a process that was killed but not yet reaped counts as gone. */
function processRuns(pid: number): boolean {
  const ps = answeredToolRun(spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }), `ps -o stat= -p ${pid}`);
  const stat = (ps.stdout ?? "").trim();
  return stat.length > 0 && !stat.startsWith("Z");
}

async function waitFor(check: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return true;
    await Bun.sleep(25);
  }
  return check();
}

/**
 * A helper that starts a child in the background, which stays in the
 * helper's process group, writes both pids, and then waits: for a minute, or,
 * with `answers`, for three seconds before it prints a token.
 */
function installHelper(home: string, answers: boolean): { path: string; helperFile: string; childFile: string } {
  const dir = join(home, "helpers");
  mkdirSync(dir, { recursive: true });
  const helperFile = join(home, "helper.pid");
  const childFile = join(home, "helper-child.pid");
  const path = join(dir, "starts-child.sh");
  writeFileSync(path, [
    "#!/bin/sh",
    "sleep 61 >/dev/null 2>&1 &",
    `echo $! > "${childFile}.$$.part" && mv "${childFile}.$$.part" "${childFile}"`,
    `echo $$ > "${helperFile}.$$.part" && mv "${helperFile}.$$.part" "${helperFile}"`,
    answers ? "sleep 3\nprintf '{\"token\":\"tok-driver\"}\\n'" : "exec sleep 60",
    "",
  ].join("\n"));
  chmodSync(path, 0o755);
  return { path, helperFile, childFile };
}

function exitEnding(signal: string | null, code: number | null): Ending | "running" {
  if (signal === "SIGHUP" || code === 129) return "hup";
  if (signal === "SIGINT" || signal === "SIGTERM" || code === 130 || code === 143) return "int";
  if (code !== null) return "exit";
  return "running";
}

async function drive(c: Case): Promise<Observation> {
  const f = fixture();
  const helper = installHelper(f.home, c.mode === "ask-nohup");
  const pids: number[] = [];
  let session: TmuxSession | null = null;
  try {
    const connection = (f.settings.providers as Record<string, Record<string, unknown>>).local;
    Object.assign(connection, { auth: { type: "command", command: [helper.path] } });
    // The terminal UI runs the helper after its first frame to list models.
    if (c.mode === "tui") Object.assign(connection, { fetch_models: true });
    // Mods ship dark; `fx mod add` needs them on (`src/core/config/experiments.zig`).
    if (c.mode === "mod-add") Object.assign(f.settings, { experimental: { mods: true } });
    f.save();
    const env = Object.fromEntries(
      Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
    );
    const started = () => existsSync(helper.helperFile) && existsSync(helper.childFile);
    const readPids = () => {
      for (const file of [helper.helperFile, helper.childFile]) pids.push(Number(readFileSync(file, "utf8").trim()));
    };

    let ending: Ending | "running" = "running";
    if (c.mode === "tui") {
      session = await TmuxSession.create({ cwd: f.workspace, env: { ...f.env, FX_SOUND: "0" }, isolated: true });
      await session.waitForComposer(15000);
      if (!(await waitFor(started, 10000))) throw new Error(`${c.name}: the helper never started`);
      readPids();
      const fxPid = session.processPid();
      if (c.send === "close") session.killPane();
      else process.kill(fxPid, c.send);
      if (!(await waitFor(() => !processRuns(fxPid), 10000))) throw new Error(`${c.name}: fx did not end`);
      const status = c.send === "close" ? null : session.recordedExitStatus();
      // A closed window ends the pane's shell too, so nothing records fx's
      // status; fx ended by the hang-up.
      ending = c.send === "close" ? "hup" : exitEnding(null, status);
    } else {
      const argv = c.mode === "ask-nohup"
        ? ["/bin/sh", "-c", 'trap "" HUP; exec "$0" ask --no-save hello', FX]
        : c.mode === "mod-add"
          ? [FX, "mod", "add", "--yes", "ssh://example.invalid/repo.git"]
          : [FX, "ask", "--no-save", "hello"];
      // The fake ssh is the helper script: it never answers git.
      if (c.mode === "mod-add") env.GIT_SSH_COMMAND = helper.path;
      const child = Bun.spawn(argv, { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
      if (!(await waitFor(started, 10000))) {
        child.kill("SIGKILL");
        throw new Error(`${c.name}: the helper never started`);
      }
      readPids();
      // git, the leader of the fake ssh's group, is fx's child.
      if (c.mode === "mod-add") pids.push(...childPids(child.pid));
      child.kill(c.send as NodeJS.Signals);
      const exited = await Promise.race([child.exited.then(() => true), Bun.sleep(20000).then(() => false)]);
      if (!exited) child.kill("SIGKILL");
      else ending = exitEnding(child.signalCode, child.exitCode);
    }
    const left = !(await waitFor(() => pids.every(pid => !processRuns(pid)), 5000));
    return { ending, left };
  } finally {
    if (session) await session.kill();
    for (const pid of pids) {
      // A process that is already gone is the expected case.
      try { process.kill(pid, "SIGKILL"); } catch {}
    }
    f.close();
  }
}

/** Whether the spec can reach the state this run ended in. */
async function reachable(c: Case, observed: Observation): Promise<boolean> {
  const dir = outDir(`process-group-driver-${c.name}`);
  const groups = observed.left ? `\\E r \\in Runs : group[r] = "alive"` : `\\A r \\in Runs : group[r] /= "alive"`;
  const state = [
    `fx = "ended"`,
    `endedBy = "${observed.ending}"`,
    `start = [s \\in Sigs |-> IF s = "int" THEN "${c.start.int}" ELSE "${c.start.hup}"]`,
    `"${c.sent}" \\in sent`,
    groups,
  ].join(" /\\ ");
  writeFileSync(join(dir, "ProcessGroupObserved.tla"), [
    "---- MODULE ProcessGroupObserved ----",
    "EXTENDS ProcessGroup",
    `NotObserved == ~(${state})`,
    "====",
    "",
  ].join("\n"));
  writeFileSync(join(dir, "observed.cfg"), [
    "INIT Init",
    "NEXT Next",
    "CONSTANTS",
    '    Runs = {"r1", "r2"}',
    '    Sigs = {"int", "hup"}',
    ...["UseForwarder", "UseStopAll", "UseQuietForwarder", "UseListCheck", "UseLeaveCheck", "UseKillFirst", "UseWait", "KeepIgnored", "RestoreOwn", "UseHangupDoor"]
      .map(name => `    ${name} = TRUE`),
    "INVARIANT NotObserved",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n"));
  const tlc = await runTlc(dir, "ProcessGroupObserved.tla", "observed.cfg", ["ProcessGroup.tla"], join(TLA_ROOT, "process_group"));
  if (tlc.violated === "NotObserved") return true;
  if (tlc.exitCode === 0) return false;
  throw new Error(`TLC failed for ${c.name}: ${tlc.output.slice(-2000)}`);
}

describe("fx along ProcessGroup.tla", () => {
  for (const c of cases) {
    const run = c.mode === "tui" ? test.skipIf(!tmuxAvailable()) : test;
    run(c.name, async () => {
      const observed = await drive(c);
      expect(observed).toEqual({ ending: c.ending, left: false });
      expect(await reachable(c, observed)).toBe(true);
    }, 60_000 + TLC_TIMEOUT_MS);
  }

  test("the spec rejects a helper left running after fx ends", async () => {
    expect(await reachable(cases[0], { ending: "hup", left: true })).toBe(false);
  }, TLC_TIMEOUT_MS);
});
