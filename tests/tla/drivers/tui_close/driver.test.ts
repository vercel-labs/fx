// Drives the built fx through the closes and exits of design-c in
// tests/tla/tui_close.
//
// TLC writes the state graph of TuiClose.tla under design-c.cfg. The driver
// runs fx in tmux in each case it can put the real fx into, and checks that
// where fx ends is one of the ends the model reaches from there:
//
// - a close signal (INT, TERM, HUP) while the event loop runs: idle, a turn in
//   flight, the alternate screen open, or both (CloseStart, then CloseFinish);
// - the exit held at its first step, inside the terminal's release
//   (`FX_TEST_SHUTDOWN_RELEASE_*`, the model's stage "c_release"), after /exit
//   with no turn or with a turn in flight. There a close signal cuts the exit
//   (SignalCut); a hold kept past the cut time lets the closer cut it at its
//   deadline (Watchdog); and the hold given back lets main end the exit
//   (MainRelease, then main's own steps);
// - a close signal at the same hold in the teardown of a start that failed
//   (a broken recordings folder). That teardown comes before the event loop
//   and begins no exit, so the signal closes fx as from an idle loop: its
//   ends are those of the idle close runs.
//
// No run makes the event loop itself fail, so the model's run errors
// (KeyExit "error") are listed.
//
// Each run checks the tty mode, the alternate screen, the clean record of a
// request in flight, the session's turn (committed, marked closed, or none),
// and the exit status: 128 + the signal for a signal, 0 for main's end and a
// deadline cut. It also checks three rules no end state shows: the time from
// the exit's start (the trace's `event=exit_begun`, or the signal for a close)
// to fx's end is within the budget (ExitWithinBudget), the MCP server fx runs
// as a child is gone once fx ended (ChildrenStopped), and an exit whose
// session saved a turn ends with its resume line once, however it ends
// (LastWords).
//
// Every reachable model state must be a run's start, a run's end, a state
// between them, or listed with the reason the driver cannot reach it. A state
// that is none of these fails the test.
//
//   bun test ./tests/tla/drivers/tui_close/driver.test.ts
//
// FX_TLA_TUI_CLOSE_RUNS="TERM shut_turn,EXIT shut_idle" runs only those runs.
// Needs tmux, Java with tla2tools.jar, and a built fx (FX_TLA_BIN or zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { shownFileState, waitForCondition } from "../../../e2e/fixtures/shared-helpers";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { parseValue } from "../graph.mjs";
import { processRuns } from "../../../e2e/tmux-helpers";
import { TLA_ROOT, runTlc, writeJson } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule, testEnvironment } from "../lib/context";

const TIMEOUT = 30_000;
const CLOSE_RECORDED_MARK = "fx-close-recorded";
const FULL_TRANSCRIPT_FOOTER = "esc close · pgup/pgdn scroll";
const SIGNALS = ["INT", "TERM", "HUP"] as const;
const SIGNUM: Record<string, number> = { INT: 2, TERM: 15, HUP: 1 };
// closer.zig exit_budget_ms, and the time the wrapper and the scheduler may
// add before the status file shows fx's end.
const BUDGET_MS = 2000;
const MARGIN_MS = 500;
// A shared MCP owner stops the servers of a connection that ended once it
// reads the end, so the server may outlive fx by a moment.
const CHILD_GRACE_MS = 2000;
const CLOSE_PHASES = ["idle", "turn", "alt", "turnalt"] as const;
const EXIT_PHASES = ["shut_idle", "shut_turn"] as const;
// The failed start's teardown, which begins no exit.
const START_ERROR = "err_shut";
const HOWS = ["INT", "TERM", "HUP", "DEADLINE", "EXIT"] as const;
const PHASE_PROMPT = (how: string, phase: string) => `Close ${how} during ${phase}.`;
const MCP_FIXTURE = join(import.meta.dirname, "..", "..", "..", "e2e", "fixtures", "mcp-modern-stdio.mjs");

type Model = Record<string, any>;
type Edge = { from: string; to: string; label: string };
type ClosePhase = (typeof CLOSE_PHASES)[number];
type ExitPhase = (typeof EXIT_PHASES)[number];
type Phase = ClosePhase | ExitPhase | typeof START_ERROR;
type How = (typeof HOWS)[number];
type Turn = "none" | "open" | "committed" | "marked" | "cancelled";
type Observed = { tty: "cooked" | "raw"; screen: "normal" | "alt"; rec: "clean" | "none"; turn: Turn; status: number };
type Graph = Awaited<ReturnType<typeof loadGraph>>;

// The labels of a close signal: none of them may run in a run that sends no
// signal, nor after the one signal a run sends.
const SIGNAL_LABELS = new Set(["SigKill", "CloseNow", "CloseStart", "CloseFinish", "SignalCut", "SignalAfterClaim", "LateSignalEnds"]);

// The close-first runs start in the steady event loop, with the closer thread
// running and idle.
function closePhase(s: Model): ClosePhase | null {
  if (s.phase !== "run" || s.setup !== "ready" || s.closing || s.closeRuns !== 0 || !s.closerUp || s.loopBlocked) return null;
  const turn = s.req === "running";
  const alt = s.screen === "alt";
  if (turn) return alt ? "turnalt" : "turn";
  return alt ? "alt" : "idle";
}

// The exit runs start at the hold: main inside the terminal's release, the
// exit running, nothing cut, the request held at the gateway.
function exitPhase(s: Model): ExitPhase | null {
  if (s.phase !== "exit" || s.stage !== "c_release" || s.claim !== "running" || s.cstage !== "none" || s.blocked) return null;
  if (s.holder !== "main" || s.words !== "full" || s.hstage !== "none") return null;
  if (s.screen !== "normal" || !s.closerUp) return null;
  if (s.endCause !== "user" || s.kids !== "running") return null;
  if (s.worker === "running" && s.req === "running") return "shut_turn";
  if (s.worker === "none" && s.req === "none") return "shut_idle";
  return null;
}

// What a real run sees of a model end. A close before any exit does not
// track the session turn in the model; its save marks the turn it found in
// flight closed (tests/tla/recovery/HeadlessClose.tla CloseResumes).
function endOf(s: Model): Observed {
  const status =
    s.endCause === "signal" || (s.endCause === "cut" && s.closeSig !== "none") ? 128 + SIGNUM[s.closeSig]! : 0;
  const turn: Turn = s.exitOn ? s.turn : s.rec === "clean" ? "marked" : "none";
  return { tty: s.tty === "cooked" ? "cooked" : "raw", screen: s.screen === "alt" ? "alt" : "normal", rec: s.rec === "clean" ? "clean" : "none", turn, status };
}

async function loadGraph(dir: string) {
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  const prev = new Map<string, Edge[]>();
  const inits: string[] = [];
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for (const line of dot.split("\n")) {
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)"/.exec(line);
    if (edge) {
      const item = { from: edge[1]!, to: edge[2]!, label: edge[3]! };
      if (item.from === item.to) continue;
      if (!next.has(item.from)) next.set(item.from, []);
      if (!prev.has(item.to)) prev.set(item.to, []);
      next.get(item.from)!.push(item);
      prev.get(item.to)!.push(item);
      continue;
    }
    const node = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"(.*)$/.exec(line);
    if (!node) continue;
    const state: Model = {};
    for (const entry of unescape(node[2]!).split(/\n(?=\/\\ )/)) {
      const match = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (match) state[match[1]!] = parseValue(match[2]!.trim());
    }
    states.set(node[1]!, state);
    if (/style\s*=\s*filled/.test(node[3]!)) inits.push(node[1]!);
  }
  return { states, next, prev, inits };
}

// The states a run can pass through and where it can end: from `starts`, the
// first edge must pass `first`, and every later edge `later`.
type RunPaths = { starts: Set<string>; between: Set<string>; ends: Set<string> };
function runPaths(graph: Graph, starts: string[], first: (edge: Edge) => boolean, later: (edge: Edge) => boolean): RunPaths {
  const between = new Set<string>();
  const ends = new Set<string>();
  const queue: string[] = [];
  const visit = (id: string) => {
    if (graph.states.get(id)!.phase === "ended") ends.add(id);
    else if (!between.has(id)) {
      between.add(id);
      queue.push(id);
    }
  };
  for (const start of starts) for (const edge of graph.next.get(start) ?? []) if (first(edge)) visit(edge.to);
  while (queue.length > 0) {
    const id = queue.shift()!;
    for (const edge of graph.next.get(id) ?? []) if (later(edge)) visit(edge.to);
  }
  return { starts: new Set(starts), between, ends };
}

// Each run's start states and paths, keyed "<how> <phase>".
function modelRuns(graph: Graph): Map<string, RunPaths> {
  const state = (id: string) => graph.states.get(id)!;
  const runs = new Map<string, RunPaths>();
  const startsOf = new Map<string, string[]>();
  for (const id of graph.states.keys()) {
    const phase = closePhase(state(id)) ?? exitPhase(state(id));
    if (!phase) continue;
    if (!startsOf.has(phase)) startsOf.set(phase, []);
    startsOf.get(phase)!.push(id);
  }
  // The MCP server never ends on its own, and the held request keeps the
  // turn's worker running while main is held.
  const held = (edge: Edge) => ["Tick", "Watchdog", "CutSave", "CutEnd"].includes(edge.label);
  for (const phase of CLOSE_PHASES) {
    const starts = startsOf.get(phase) ?? [];
    for (const sig of SIGNALS) {
      runs.set(
        `${sig} ${phase}`,
        runPaths(graph, starts, (edge) => edge.label === "CloseStart" && state(edge.to).closeSig === sig, (edge) => edge.label === "CloseFinish"),
      );
    }
  }
  for (const phase of EXIT_PHASES) {
    const starts = startsOf.get(phase) ?? [];
    for (const sig of SIGNALS) {
      runs.set(`${sig} ${phase}`, runPaths(graph, starts, (edge) => edge.label === "SignalCut" && state(edge.to).closeSig === sig, held));
    }
    runs.set(`DEADLINE ${phase}`, runPaths(graph, starts, held, held));
    runs.set(
      `EXIT ${phase}`,
      runPaths(graph, starts, (edge) => edge.label === "MainRelease", (edge) => !SIGNAL_LABELS.has(edge.label) && edge.label !== "KidEnd"),
    );
  }
  for (const sig of SIGNALS) runs.set(`${sig} ${START_ERROR}`, runs.get(`${sig} idle`)!);
  return runs;
}

// Why the driver runs no case that starts in, passes, or ends in this state,
// judged from the state alone; null when the state itself gives no reason.
function ownReason(s: Model): string | null {
  if (s.phase === "setup" || s.setup !== "ready") return "startup before the first frame: the handlers and raw mode are not both in place, and no signal can be timed there";
  if (!s.closerUp) return "the closer thread did not start; design c needs it, and only a failed thread creation leaves it out";
  if (s.loopBlocked) return "the event loop is blocked; the flag is not visible from outside, and design c's exit never waits on the loop";
  if (s.kids === "ended") return "the MCP server ended on its own; the runs' server never does";
  if (s.phase === "exit" && (s.stage === "c_words" || s.stage === "c_begin")) return "the exit's first steps before it begins (the lift of the resume request, the count, the kept last words); no test hold pauses main there, and the closer cannot see the exit yet";
  if (s.inExit && !s.exitOn) return "an exit that never began; the TUI always begins its exit, and closer.finishExit from open, for a host with no beginExit, has its closer unit test";
  if (s.claim === "close" || s.hstage !== "none") return "a close fx starts on its own thread during the exit (closer.claimClose); no TUI exit does it, and the closer unit tests check it";
  if (s.holder === "other") return "an exit quit from a subagent's or another instance's screen; tests/e2e/tui-resume.test.ts and tui-host-switch.test.ts cut those";
  if (s.exitOn && s.endCause === "error") return "a run error in the event loop; no run makes the loop fail without a test-only hook, and a failed start begins no exit";
  if (s.exitOn && s.endCause === "user" && s.kids === "none") return "an exit with no child running; the driver's runs keep an MCP server running";
  if (s.phase === "exit" && s.stage === "c_release" && s.screen === "alt") return "an exit from the full-transcript screen; the driver types /exit at the composer";
  if (s.exitOn && s.stage === "c_release" && s.worker === "ended") return "the turn's worker ended while main was held; the gateway holds the request, so it cannot end before main stops it";
  if (s.exitOn && s.closeSig !== "none" && s.stage !== "c_release") return `a close signal after main passed the hold, at its step "${s.stage}", where no test hold pauses it`;
  if (s.exitOn && s.claim === "claimed" && s.endCause === "signal") return "a close signal after exit_claimed; no test hold pauses main between its claim and its end";
  if (s.closing) return "the closer has taken its first step and has not finished; the end is the only state the driver sees";
  return null;
}

function enabledTtyFlags(sttyOutput: string): string[] {
  const words = new Set(sttyOutput.split(/\s+/));
  return ["isig", "icanon", "echo"].filter((flag) => words.has(flag));
}

// The session's own tmux server answers (tests/e2e/tmux-helpers.ts TmuxSession.run).
function alternateScreenOn(session: { name: string; run(args: readonly string[], options: { encoding: "utf8" }): string }): boolean {
  const state = session.run(["display-message", "-p", "-t", `${session.name}:0.0`, "#{alternate_on}"], { encoding: "utf8" }).trim();
  return state === "1";
}

// The deadline ends a wait on a fx that hangs; it is not how the wait is met.
function within<T>(event: Promise<T>, label: string): Promise<T> {
  const expired = new Promise<never>((_, reject) => {
    AbortSignal.timeout(TIMEOUT).addEventListener("abort", () => reject(new Error(`timed out waiting for ${label}`)));
  });
  return Promise.race([event, expired]);
}

// Polls for the file rather than watch its folder: Bun can report a file's
// creation and no event for a write right after it.
async function waitForFile(path: string): Promise<void> {
  if (!(await waitForCondition(() => existsSync(path), TIMEOUT))) {
    throw new Error(`Timed out after ${TIMEOUT} ms waiting for ${path}; its folder holds:\n${shownFileState(dirname(path))}`);
  }
}

// Whether a process still runs. A zombie has ended: its parent has not read
// its status yet, which a parent that adopts orphans may never do.
function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
  } catch {
    return false;
  }
  if (existsSync("/proc")) {
    try {
      return !/^State:\s+Z/m.test(readFileSync(`/proc/${pid}/status`, "utf8"));
    } catch {
      return false;
    }
  }
  // No /proc, as on macOS: ask ps, with a deadline. A ps that does not
  // answer says nothing about the process, so it throws.
  return processRuns(pid);
}

async function gone(pid: number, ms: number): Promise<boolean> {
  const until = Date.now() + ms;
  while (alive(pid)) {
    if (Date.now() > until) return false;
    await Bun.sleep(20);
  }
  return true;
}

// The last clean-close flag saved in any session of `home`. A record that a
// later record cleared counts as not clean.
function lastRecordClean(home: string, saved: any): boolean {
  let last = false;
  if (!existsSync(saved.storeRoot(home))) return false;
  for (const id of saved.savedSessionIds(home)) {
    const text = readFileSync(join(saved.sessionDir(home, id), "log.jsonl"), "utf8");
    for (const entry of saved.parseEndedJsonlLines(text)) {
      if (entry.kind !== "item" || entry.type !== "recovery") continue;
      const hex = entry.data?.record;
      last = typeof hex === "string" && (Buffer.from(hex, "hex")[2]! & 1) !== 0;
    }
  }
  return last;
}

// The newest turn in the sessions of `home`, as the next launch reads it:
// "committed" once its end is written (`turn_committed`, or
// `turn_interrupted` for any reason, the cancel of an exit included),
// "marked" for the close's mark with no end, "cancelled" for a cancel's mark
// with no end, else "open", or "none".
function lastTurn(home: string, saved: any): Turn {
  let turn: Turn = "none";
  if (!existsSync(saved.storeRoot(home))) return turn;
  for (const id of saved.savedSessionIds(home)) {
    const text = readFileSync(join(saved.sessionDir(home, id), "log.jsonl"), "utf8");
    for (const entry of saved.parseEndedJsonlLines(text)) {
      if (entry.kind === "turn_started") turn = "open";
      else if (entry.kind === "item" && entry.type === "turn_closing" && turn === "open") turn = "marked";
      else if (entry.kind === "turn_cancelling") turn = "cancelled";
      else if (entry.kind === "turn_committed" || entry.kind === "turn_interrupted") turn = "committed";
    }
  }
  return turn;
}

// The time of the trace's `event=exit_begun` line, or null.
function exitBegun(trace: string): number | null {
  if (!existsSync(trace)) return null;
  const match = /^(\d+) \[app\] event=exit_begun/m.exec(readFileSync(trace, "utf8"));
  return match ? Number(match[1]) : null;
}

type Real = Observed & { elapsedMs: number | null; child: "none" | "stopped" | "left"; ttyText: string; resumeLines: number };

// One real run: fx under a wrapper that records the tty mode and the exit status
// once fx has ended. The pane stays open so the screen can be read afterwards.
async function realRun(helpers: any, saved: any, how: How, phase: Phase): Promise<Real> {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-close-${how.toLowerCase()}-${phase}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const mcpPid = join(root, "mcp.pid");
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({ mcp: { fixture: { type: "local", command: [process.execPath, MCP_FIXTURE], enabled: true, environment: { FX_MCP_PID_PATH: mcpPid } } } }),
  );
  const prompt = PHASE_PROMPT(how, phase);
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(prompt)) {
      heldNow();
      return new Promise<Response>(() => {});
    }
    return helpers.fakeGatewayFinalText("UNRELATED");
  });
  const stderrPath = join(root, "stderr.log");
  const ttyAfter = join(root, "tty-after.txt");
  const statusPath = join(root, "status.txt");
  const heldPath = join(root, "shutdown.held");
  const releasePath = join(root, "shutdown.release");
  const trace = join(root, "trace.log");
  const wrapper = join(root, "wrapper.sh");
  const isExit = (EXIT_PHASES as readonly string[]).includes(phase);
  const atHold = isExit || phase === START_ERROR;
  if (phase === START_ERROR) {
    writeFileSync(join(home, ".fx", "recordings"), "not-a-directory");
  }
  writeFileSync(stderrPath, "");
  writeFileSync(
    wrapper,
    [
      "#!/bin/sh",
      shellQuote(binary),
      "code=$?",
      `/bin/stty -a > ${shellQuote(`${ttyAfter}.tmp`)}`,
      `/bin/mv ${shellQuote(`${ttyAfter}.tmp`)} ${shellQuote(ttyAfter)}`,
      `printf '%s\\n' "$code" > ${shellQuote(`${statusPath}.tmp`)}`,
      `/bin/mv ${shellQuote(`${statusPath}.tmp`)} ${shellQuote(statusPath)}`,
      `echo ${CLOSE_RECORDED_MARK}`,
      'exit "$code"',
      "",
    ].join("\n"),
  );
  const session = await helpers.TmuxSession.create({
    cmd: `/bin/sh ${shellQuote(wrapper)}`,
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-tui-close-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      NO_COLOR: "1",
      FX_TRACE_LOG: trace,
      // A ThreadSanitizer build sleeps atexit_sleep_ms (1000 by default) in
      // its _exit, which is not fx's exit; other builds ignore the name.
      TSAN_OPTIONS: `${process.env.TSAN_OPTIONS ?? ""} atexit_sleep_ms=0`.trim(),
      ...(atHold ? { FX_TEST_SHUTDOWN_RELEASE_HELD: heldPath, FX_TEST_SHUTDOWN_RELEASE_RELEASE: releasePath } : {}),
      ...(phase === START_ERROR ? { FX_DEBUG_RECORD: "1" } : {}),
    },
    stderrPath,
    width: 100,
    height: 32,
    remainOnExit: true,
  });
  try {
    if (phase !== START_ERROR) {
      await session.waitForComposer(TIMEOUT);
      // A launch starts no MCP server; the first /mcp command starts the ones fx holds no tool names of.
      await session.sendText("/mcp show fixture");
      await waitForFile(mcpPid);
    }
    if (phase === "turn" || phase === "turnalt" || phase === "shut_turn") {
      await session.sendText(prompt);
      await within(held, "the held request");
    }
    if (phase === "alt" || phase === "turnalt") {
      await session.sendKeys("C-o");
      await session.waitForText(FULL_TRANSCRIPT_FOOTER, TIMEOUT);
    }
    if (phase === "shut_idle" || phase === "shut_turn") {
      await session.sendText("/exit");
    }
    if (atHold) {
      await waitForFile(heldPath);
    }
    const wrapperPid = session.processPid();
    const children = execFileSync("pgrep", ["-P", String(wrapperPid)], { encoding: "utf8", timeout: 10_000 }).trim().split("\n");
    if (children.length !== 1) throw new Error(`expected one child of wrapper ${wrapperPid}, saw ${children.length}`);
    const sentAt = Date.now();
    if ((SIGNALS as readonly string[]).includes(how)) process.kill(Number(children[0]), `SIG${how}` as NodeJS.Signals);
    if (how === "EXIT") writeFileSync(releasePath, "go");
    await Promise.race([
      waitForFile(statusPath),
      session.waitForText(CLOSE_RECORDED_MARK, TIMEOUT).then(() => waitForFile(statusPath)),
    ]);
    const endedAt = statSync(statusPath).mtimeMs;
    const begun = isExit ? exitBegun(trace) : sentAt;
    let child: Real["child"] = "none";
    if (existsSync(mcpPid)) child = (await gone(Number(readFileSync(mcpPid, "utf8").trim()), CHILD_GRACE_MS)) ? "stopped" : "left";
    const ttyText = readFileSync(ttyAfter, "utf8");
    const scrollback = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
    return {
      tty: enabledTtyFlags(ttyText).length === 3 ? "cooked" : "raw",
      screen: alternateScreenOn(session) ? "alt" : "normal",
      rec: lastRecordClean(home, saved) ? "clean" : "none",
      turn: lastTurn(home, saved),
      status: Number(readFileSync(statusPath, "utf8").trim()),
      elapsedMs: begun === null ? null : Math.round(endedAt - begun),
      child,
      ttyText,
      resumeLines: scrollback.split("Resume this session with:\nfx --resume ").length - 1,
    };
  } finally {
    await session.kill();
    gateway.stop();
    if (process.env.FX_TLA_KEEP) console.log(`kept ${root}`);
    else rmSync(root, { recursive: true, force: true });
  }
}

test.skipIf(!isTmux())("every reachable close and exit of design-c is run or listed, and each run ends as the model allows", async () => {
  const helpers = await targetHelpers();
  const saved = await targetModule("saved-sessions.ts");
  const dir = join(artifacts, "tlc");
  const run = await runTlc(dir, "TuiClose", "design-c.cfg", ["TuiClose.tla", "design-c.cfg"], join(TLA_ROOT, "tui_close"), ["-dump", "dot,actionlabels", "graph"]);
  expect(run.exitCode).toBe(0);
  expect(run.violated).toBeNull();
  const graph = await loadGraph(dir);
  const state = (id: string) => graph.states.get(id)!;
  const runs = modelRuns(graph);

  // Each reachable state gets one verdict: a run's start, a run's end, a state
  // a run passes, or the reason the driver cannot reach it.
  type Verdict = { kind: "start" | "end" | "between"; key: string } | { kind: "listed"; reason: string };
  const verdicts = new Map<string, Verdict>();
  for (const [key, paths] of runs) {
    for (const id of paths.starts) verdicts.set(id, { kind: "start", key });
  }
  for (const [key, paths] of runs) {
    for (const id of paths.ends) if (!verdicts.has(id)) verdicts.set(id, { kind: "end", key });
  }
  for (const [key, paths] of runs) {
    for (const id of paths.between) if (!verdicts.has(id)) verdicts.set(id, { kind: "between", key });
  }
  for (const id of graph.states.keys()) {
    if (verdicts.has(id)) continue;
    const reason = ownReason(state(id));
    if (reason) verdicts.set(id, { kind: "listed", reason });
  }
  // A state with no reason of its own follows a listed state: it takes that
  // state's reason.
  for (let changed = true; changed; ) {
    changed = false;
    for (const id of graph.states.keys()) {
      if (verdicts.has(id)) continue;
      const from = (graph.prev.get(id) ?? []).map((edge) => verdicts.get(edge.from)).find((verdict) => verdict?.kind === "listed");
      if (!from) continue;
      verdicts.set(id, { kind: "listed", reason: (from as { reason: string }).reason });
      changed = true;
    }
  }
  const unclassified = [...graph.states.keys()].filter((id) => !verdicts.has(id));
  expect(unclassified.slice(0, 5).map((id) => ({ id, vars: state(id) }))).toEqual([]);

  const only = process.env.FX_TLA_TUI_CLOSE_RUNS?.split(",").map((key) => key.trim());
  const failures: string[] = [];
  const results: Record<string, unknown> = {};
  for (const [key, paths] of runs) {
    if (only && !only.includes(key)) continue;
    const allowed = new Map<string, Observed>();
    for (const id of paths.ends) allowed.set(JSON.stringify(endOf(state(id))), endOf(state(id)));
    if (paths.starts.size === 0 || allowed.size === 0) {
      failures.push(`${key}: the driver runs it, but the model has no ${paths.starts.size === 0 ? "start" : "end"} for it`);
      continue;
    }
    const [how, phase] = key.split(" ") as [How, Phase];
    const real = await realRun(helpers, saved, how, phase);
    const got: Observed = { tty: real.tty, screen: real.screen, rec: real.rec, turn: real.turn, status: real.status };
    results[key] = { real: got, elapsedMs: real.elapsedMs, child: real.child, allowed: [...allowed.values()], tty: real.ttyText };
    console.log(`${key}: ${JSON.stringify(got)} in ${real.elapsedMs} ms, child ${real.child}`);
    if (!allowed.has(JSON.stringify(got))) failures.push(`${key}: fx ${JSON.stringify(got)}, model allows ${JSON.stringify([...allowed.values()])}`);
    // ExitWithinBudget: from the exit's start, or the signal of a close, which
    // sets its own deadline, fx ends by the deadline.
    if (real.elapsedMs === null) failures.push(`${key}: the trace has no exit_begun line`);
    else if (real.elapsedMs > BUDGET_MS + MARGIN_MS) failures.push(`${key}: fx ended ${real.elapsedMs} ms after the exit began (ExitWithinBudget, ${BUDGET_MS} ms)`);
    // ChildrenStopped.
    // A failed start starts no server.
    const wantChild = phase === START_ERROR ? "none" : "stopped";
    if (real.child !== wantChild) failures.push(`${key}: the MCP server is ${real.child}, want ${wantChild} (ChildrenStopped)`);
    // LastWords: the exit with a turn saved its session, so each end of it
    // names that session once. A close from the event loop is no exit.
    if (phase === "shut_turn" && real.resumeLines !== 1) failures.push(`${key}: the resume line shows ${real.resumeLines} times, want once (LastWords)`);
  }

  const listed = [...verdicts].filter(([, verdict]) => verdict.kind === "listed").map(([id, verdict]) => ({ id, reason: (verdict as any).reason, vars: state(id) }));
  const count = (kind: string) => [...verdicts.values()].filter((verdict) => verdict.kind === kind).length;
  const byReason = new Map<string, number>();
  for (const item of listed) byReason.set(item.reason, (byReason.get(item.reason) ?? 0) + 1);
  const report = { states: graph.states.size, starts: count("start"), ends: count("end"), between: count("between"), listed: listed.length, byReason: Object.fromEntries(byReason), runs: results, failures };
  writeJson(join(artifacts, "report.json"), report);
  writeFileSync(
    join(artifacts, "unreached.md"),
    [`# States the driver does not reach (${listed.length} of ${graph.states.size})`, "", ...listed.map((item) => `- ${item.id}: ${item.reason}. ${JSON.stringify(item.vars)}`), ""].join("\n"),
  );
  console.log(`model: ${graph.states.size} states: ${report.starts} run starts, ${report.ends} run ends, ${report.between} between them, ${listed.length} listed; report in ${artifacts}`);
  for (const [reason, n] of byReason) console.log(`  ${n} listed: ${reason}`);
  expect(failures).toEqual([]);
}, 20 * 60_000);

test.skipIf(!isTmux())("an idle upgrade cut before the first turn reaches a TuiRelaunch end", async () => {
  const dir = join(artifacts, "relaunch");
  const cfg = "relaunch-design-a.cfg";
  const checked = await runTlc(dir, "TuiRelaunch", cfg, ["TuiRelaunch.tla", cfg], join(TLA_ROOT, "tui_close"), ["-dump", "dot,actionlabels", "graph"]);
  expect(checked.exitCode).toBe(0);
  const graph = await loadGraph(dir);
  const ends = [...graph.states.values()].filter(s => s.ended && s.req === "committed" && s.ender === "cut");
  expect(ends.length).toBeGreaterThan(0);

  const helpers = await targetHelpers();
  const home = join(dir, "home");
  mkdirSync(home);
  const exe = join(dir, "fx");
  copyFileSync(binary, exe);
  const argv = join(dir, "argv");
  const held = join(dir, "held");
  const release = join(dir, "release");
  const trace = join(dir, "trace");
  const upgrade = helpers.startUpgradeServer(dir, argv, { relaunchEnv: { FX_AUTO_UPGRADE: "0" } });
  const gateway = helpers.startFakeGateway([helpers.fakeGatewayFinalText("FRESH_REPLY")]);
  let session;
  try {
    session = await helpers.TmuxSession.create({
      cmd: shellQuote(exe), cwd: dir, remainOnExit: true,
      env: {
        HOME: home, FX_SOUND: "0", FX_AUTO_UPGRADE: "1", FX_TEST_UPGRADE_BASE_URL: upgrade.baseUrl,
        FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200", FX_TEST_UPGRADE_IDLE_QUIET_MS: "100",
        FX_TEST_SHUTDOWN_RELEASE_HELD: held, FX_TEST_SHUTDOWN_RELEASE_RELEASE: release,
        FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "app,shutdown,upgrade",
        AI_GATEWAY_API_KEY: "fake-tui-relaunch-key", FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
    });
    await waitForFile(held);
    const pane = session;
    expect(await waitForCondition(() => pane.paneStatus().dead || existsSync(argv), TIMEOUT)).toBe(true);
    expect(readFileSync(trace, "utf8")).toContain("exit_cut reason=deadline");
    const execs = existsSync(argv) ? readFileSync(argv, "utf8").trim().split("\n").length : 0;
    const lines = (await pane.captureFullScrollback()).split("Resume this session with:").length - 1;
    const res = pane.paneStatus().dead ? "failed" : "ok";
    expect(ends.some(s => s.execs === execs && s.lines === lines && s.res === res)).toBe(true);
    expect(res).toBe("ok");
    writeFileSync(release, "go");
    await pane.waitForText("fx has been updated", TIMEOUT);
    await pane.sendText("FIRST_PROMPT");
    await pane.waitForReplyAndTurnEnd("FRESH_REPLY", TIMEOUT);
    await pane.sendText("/exit");
    expect(await waitForCondition(() => pane.paneStatus().dead, TIMEOUT)).toBe(true);
    expect(pane.paneStatus().status).toBe(0);
  } finally {
    writeFileSync(release, "go");
    await session?.kill();
    gateway.stop();
    upgrade.stop();
  }
}, 120_000);

// The folder restart (D112) commits its relaunch as an update does. Its exec
// fails when no fx is left at the path this one started from.
for (const res of ["ok", "failed"] as const) {
  test.skipIf(!isTmux())(`a folder restart cut at the deadline reaches a TuiRelaunch end: ${res}`, async () => {
    const dir = join(artifacts, `folder-relaunch-${res}`);
    const cfg = "relaunch-design-a.cfg";
    const checked = await runTlc(dir, "TuiRelaunch", cfg, ["TuiRelaunch.tla", cfg], join(TLA_ROOT, "tui_close"), ["-dump", "dot,actionlabels", "graph"]);
    expect(checked.exitCode).toBe(0);
    const graph = await loadGraph(dir);
    const ends = [...graph.states.values()].filter(s => s.ended && s.req === "committed" && s.ender === "cut");

    const helpers = await targetHelpers();
    const home = join(dir, "home");
    const first = join(dir, "first");
    const other = join(dir, "other");
    for (const folder of [home, first, other]) mkdirSync(folder);
    const exe = join(dir, "fx");
    copyFileSync(binary, exe);
    const held = join(dir, "held");
    const release = join(dir, "release");
    const trace = join(dir, "trace");
    const gateway = helpers.startDynamicFakeGateway(() => helpers.fakeGatewayFinalText("SAVED_REPLY"));
    const fxEnv = {
      HOME: home, FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_PERMISSION_MODE: "full-access",
      AI_GATEWAY_API_KEY: "fake-tui-relaunch-key", FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    };
    let session;
    try {
      // Async: the fake gateway answers on this process's event loop.
      const ask = Bun.spawn([exe, "ask", "--json", "FOLDER_START"], { cwd: first, env: testEnvironment(fxEnv), stdin: "ignore", stdout: "pipe", stderr: "pipe" });
      const saved = await new Response(ask.stdout).text();
      expect(await ask.exited).toBe(0);
      const id: string = JSON.parse(saved).session_id;
      session = await helpers.TmuxSession.create({
        cmd: `${shellQuote(exe)} --resume ${id}`, cwd: other, remainOnExit: true, width: 400, height: 30,
        env: {
          ...fxEnv,
          FX_TEST_SHUTDOWN_RELEASE_HELD: held, FX_TEST_SHUTDOWN_RELEASE_RELEASE: release,
          FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "app,shutdown,upgrade",
        },
      });
      const pane = session;
      await pane.waitForText("Restart fx there?", TIMEOUT);
      if (res === "failed") rmSync(exe);
      await pane.sendKeys("Enter");
      await waitForFile(held);
      // The restarted fx shows the session it resumed, or the failed one ends.
      if (res === "ok") await pane.waitForPane((text: string) => !text.includes("Restart fx there?") && text.includes("SAVED_REPLY"), TIMEOUT);
      else expect(await waitForCondition(() => pane.paneStatus().dead, TIMEOUT)).toBe(true);
      const traced = readFileSync(trace, "utf8");
      expect(traced).toContain("exit_cut reason=deadline");
      const execs = traced.split("event=relaunch_after_deadline").length - 1;
      const scrollback = await pane.captureFullScrollback();
      const lines = scrollback.split("Resume the session from that folder with:").length - 1 + scrollback.split("Resume this session with:").length - 1;
      const reached = pane.paneStatus().dead ? "failed" : "ok";
      expect(reached).toBe(res);
      expect(ends.some(s => s.execs === execs && s.lines === lines && s.res === reached)).toBe(true);
      if (res === "failed") {
        expect(pane.paneStatus().status).toBe(1);
        return;
      }
      writeFileSync(release, "go");
      await pane.sendText("/exit");
      expect(await waitForCondition(() => pane.paneStatus().dead, TIMEOUT)).toBe(true);
      expect(pane.paneStatus().status).toBe(0);
    } finally {
      writeFileSync(release, "go");
      await session?.kill();
      gateway.stop();
    }
  }, 120_000);
}

function isTmux(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "pipe" });
    return true;
  } catch {
    return false;
  }
}
