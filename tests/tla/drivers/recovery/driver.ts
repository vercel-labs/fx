// Walks fx's request-recovery module (src/core/recovery/recovery.zig) along
// its model, tests/tla/recovery/Recovery.tla.
//
// TLC writes the model's state graph. The driver walks to every edge of the
// graph along a shortest path, so every model transition is checked at least
// once, and then follows seeded random paths. Each model step becomes
// operations on lab.zig, which runs the real module and plays fx's part
// around it. After every step the module's state, its plan, the status it
// shows, and the saved record must match the model's next state. Steps that
// belong to the world (the network, the gateway, a fault only the user can
// fix) reach the module only through the next answer, so they change nothing
// the lab holds. The model starts on either kind of host, one that can ask
// the user and one that cannot, so the graph has an initial state for each.
// The module treats both alike; only fx's end of a request that needs the
// user differs (HostEnds). A request whose provider names its own waits for
// its 5xx (`capped`, the Google AI Ultra plan's 503 and 504) starts on every
// host but the budgeted one, so the graph has five initial states.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/recovery/driver.ts
//   bun tests/tla/drivers/recovery/driver.ts --self-check
//   bun tests/tla/drivers/recovery/driver.ts --walks 1000 --steps 80 --seed 7
//
// Exit codes: 0 every walk matched, 1 a mismatch (or a self-check that was
// not rejected), 2 a toolchain or build failure.
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; inits: string[] };
type Op = Record<string, unknown> & { continues?: boolean; crashes?: number };
type Result = {
  plan: { save: boolean; send: { compact: boolean; no_fast: boolean; no_effort_updates: boolean } | null; status: { kind: string; need: string | null } | null; finish: string | null } | null;
  state: { phase: string; need: string | null; attempt: number; clean: boolean; flowing: boolean; streak: number; streak_kind: string | null; no_effort_updates: boolean; heals: boolean };
  disk: { ph: string; clean: boolean; deaths: number; need: string | null; cause: string | null } | null;
  error: string | null;
};
type Step = { label: string; from: string; to: string; ops: Op[] };
type Walk = { steps: Step[] };

const MaxAttempt = 3; // Recovery.tla MaxAttempt
const FilterResends = 3; // Recovery.tla FilterResends
const Active = new Set(["working", "waiting", "need_user"]);
// Steps after which the model has a send on the wire, when it has one.
const Sends = new Set(["Init", "TimerFires", "SignInPoll", "HealPoll", "UserActs", "Relaunch", "Continue", "Blocked", "Refused"]);

function flag(name: string): boolean {
  return process.argv.includes(name);
}

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  if (at < 0) return fallback;
  const value = Number(process.argv[at + 1]);
  if (!Number.isInteger(value) || value < 0) throw new Error(`${name} takes a whole number`);
  return value;
}

const options = {
  selfCheck: flag("--self-check"),
  walks: option("--walks", 300),
  steps: option("--steps", 60),
  seed: option("--seed", 1),
  faults: option("--faults", 3),
};

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

// mulberry32: small, seedable, and the same in every runtime.
function rng(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function buildLab(moduleSource: string, out: string, name: string): string {
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "--dep", "recovery",
      `-Mroot=${join(TLA_ROOT, "drivers", "recovery", "lab.zig")}`, `-Mrecovery=${moduleSource}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    MaxFaults = ${options.faults}`,
    "    Ladder = 3", `    Bug = "none"`, ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "Recovery", "Driver.cfg", ["Recovery.tla"], join(TLA_ROOT, "recovery"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on Recovery.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  const inits: string[] = [];
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for (const line of dot.split("\n")) {
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)"/.exec(line);
    if (edge) {
      const [, from, to, label] = edge;
      if (!next.has(from!)) next.set(from!, []);
      next.get(from!)!.push({ to: to!, label: label! });
      continue;
    }
    const node = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"(.*)$/.exec(line);
    if (!node) continue;
    const [, id, label, rest] = node;
    const state: Model = {};
    for (const entry of unescape(label!).split(/\n(?=\/\\ )/)) {
      const match = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (match) state[match[1]!] = parseValue(match[2]!.trim());
    }
    states.set(id!, state);
    if (/style\s*=\s*filled/.test(rest!)) inits.push(id!);
  }
  if (inits.length !== 5) fail(2, `the graph has ${inits.length} initial states, not one for each kind of host and request`);
  console.log(`graph: ${states.size} states, ${run.durationMs} ms`);
  return { states, next, inits };
}

// The operations one model step becomes. `Respond` answers as the world
// stands, in the model's order: no network, then trouble only the user can
// fix, then a broken gateway, otherwise a complete answer. A broken gateway
// fails as a 5xx or as a refused login, and a sign-in wait resends at the end
// of its wait or when the sign-in fx opened closes, by the attempt's parity,
// so both of each are walked. A capped request's broken gateway is always a
// 5xx that carries the provider's waits: the Google AI Ultra plan has no
// refused fx login. A block is a content filter's failure, and
// fx ending a request nobody can answer drops the module's state, since
// that host keeps no record. Trouble only the user can fix is a plan limit
// when the model's next state says so: a Codex or Grok usage limit, a
// used-up AI Gateway budget, or out of credits, which heal by themselves,
// or a Gemini daily limit, which does not. Its resend at the reset comes
// after five minutes, since it names none, or, out of credits, when a
// request on the same key works. The person answers it by picking another
// model, since a plain continue does not.
// A wait keeps its attempt until it sends, so its kind is the same at the
// failure and at its own resend.
function healingWait(attempt: number): "budget" | "plan_limit" | "credits" {
  return (["budget", "plan_limit", "credits"] as const)[attempt % 3]!;
}

function healingFailure(attempt: number): Op {
  switch (healingWait(attempt)) {
    case "budget": return { op: "failed", kind: "quota", heals: true, budget: true };
    case "plan_limit": return { op: "failed", kind: "daily_limit", heals: true };
    case "credits": return { op: "failed", kind: "quota", heals: true };
  }
}

function opsFor(label: string, s: Model, t: Model): Op[] {
  switch (label) {
    // A minute of silence on the wire first, as on a slow link: a resend's
    // retry status must still show when the first byte comes
    // (RetryStaysUntilAnswer).
    case "Responding": return [{ op: "silent" }, { op: "event", name: "responding" }];
    case "Respond":
      if (s.net === "down") return [{ op: "failed", kind: "offline" }];
      // A wait that heals is a used-up AI Gateway budget, a plan limit, or
      // out of credits, by the attempt, so all three are walked.
      if (s.needUser && t.planLimit === "heals") return [healingFailure(s.attempt)];
      if (s.needUser && t.planLimit === "waits") return [{ op: "failed", kind: "daily_limit" }];
      if (s.needUser) return [{ op: "failed", kind: "sign_in" }];
      if (s.gateway === "broken" && s.capped) return [{ op: "failed", kind: "server", capped: true }];
      if (s.gateway === "broken") return [{ op: "failed", kind: s.attempt % 2 === 0 ? "refused" : "server" }];
      return [{ op: "event", name: "succeeded" }];
    case "SignInPoll":
      return s.attempt % 2 === 0 ? [{ op: "event", name: "sign_in_closed" }] : [{ op: "poll" }];
    // Out of credits heals when a request on the same key works in any fx
    // window, and the second signal finds the resend on the wire
    // (BillingWait.tla SignalSeen, OncePerSignal). A plan limit's wait
    // takes no signal and sends at its reset.
    case "HealPoll":
      if (healingWait(s.attempt) === "credits") return [{ op: "event", name: "billing_signal" }, { op: "event", name: "billing_signal" }];
      if (healingWait(s.attempt) === "plan_limit") return [{ op: "event", name: "billing_signal" }, { op: "poll" }];
      return [{ op: "poll" }];
    case "Blocked": return [{ op: "failed", kind: "content_filter" }];
    case "Refused": return [{ op: "failed", kind: "rejected", updates_refused: true }];
    case "HostEnds": return [{ op: "abandon" }];
    case "Drop": return [{ op: "failed", kind: "dropped" }];
    case "LocalFails": return [{ op: "failed", kind: "not_sent" }];
    case "TimerFires": return [{ op: "wait" }];
    case "Crash": return [{ op: "exit" }];
    case "Close": return [{ op: "event", name: "closing" }, { op: "exit" }];
    case "Relaunch": return [{ op: "start", resume: true, crashes: s.deaths }];
    case "Yield": return [{ op: "event", name: "closing" }, { op: "exit" }];
    case "Continue": return [{ op: "start", resume: true, continues: true, crashes: s.deaths }];
    case "UserCancels": return [{ op: "event", name: "user_cancel" }];
    case "UserActs": return [{ op: "event", name: s.planLimit === "none" ? "user_continue" : "model_picked" }];
    case "PickDuringPoll": return [{ op: "event", name: "model_picked" }];
    case "NetDown": case "NetUp": case "GatewayBreak": case "GatewayHeal": case "NeedUserFault":
    case "TroubleClears": case "FilterFault": case "FilterClears": case "RefusalFault": case "RefusalClears":
    case "LocalFault": case "LocalClears":
      return [];
    default:
      throw new Error(`no mapping for model action ${label}`);
  }
}

const initStep = (graph: Graph, init: string): Step => {
  const s = graph.states.get(init)!;
  return {
    label: "Init", from: init, to: init,
    ops: [{ op: "walk" }, { op: "start", resume: false, budgeted: Boolean(s.budgeted) }],
  };
};

// Each walk picks among the possible next steps in proportion to
// 1 / (1 + how often their action was taken so far), so rare actions such as
// a close or a crash loop are exercised as often as Esc.
function randomWalks(graph: Graph, seed: number): Walk[] {
  const random = rng(seed);
  const walks: Walk[] = [];
  const taken = new Map<string, number>();
  for (let w = 0; w < options.walks; w += 1) {
    const init = graph.inits[w % graph.inits.length]!;
    const steps: Step[] = [initStep(graph, init)];
    let at = init;
    for (let i = 0; i < options.steps; i += 1) {
      const edges = (graph.next.get(at) ?? []).filter((edge) => edge.to !== at);
      if (edges.length === 0) break;
      const weights = edges.map((candidate) => 1 / (1 + (taken.get(candidate.label) ?? 0)));
      let pick = random() * weights.reduce((sum, weight) => sum + weight, 0);
      let edge = edges[edges.length - 1]!;
      for (let k = 0; k < edges.length; k += 1) {
        pick -= weights[k]!;
        if (pick < 0) { edge = edges[k]!; break; }
      }
      taken.set(edge.label, (taken.get(edge.label) ?? 0) + 1);
      steps.push({ label: edge.label, from: at, to: edge.to, ops: opsFor(edge.label, graph.states.get(at)!, graph.states.get(edge.to)!) });
      at = edge.to;
    }
    walks.push({ steps });
  }
  return walks;
}

// One walk per edge of the graph: the shortest path from the initial state to
// the edge's source, then the edge. Every model transition is checked against
// the module at least once.
function edgeWalks(graph: Graph): Walk[] {
  const parent = new Map<string, { from: string; label: string } | null>(graph.inits.map((id) => [id, null]));
  const queue = [...graph.inits];
  for (let at = 0; at < queue.length; at += 1) {
    const id = queue[at]!;
    for (const edge of graph.next.get(id) ?? []) {
      if (edge.to === id || parent.has(edge.to)) continue;
      parent.set(edge.to, { from: id, label: edge.label });
      queue.push(edge.to);
    }
  }
  const walks: Walk[] = [];
  for (const id of queue) {
    for (const edge of graph.next.get(id) ?? []) {
      if (edge.to === id) continue;
      const hops: { from: string; to: string; label: string }[] = [{ from: id, to: edge.to, label: edge.label }];
      let root = id;
      for (let at = id; parent.get(at); at = parent.get(at)!.from) {
        const link = parent.get(at)!;
        hops.unshift({ from: link.from, to: at, label: link.label });
        root = link.from;
      }
      const steps: Step[] = [initStep(graph, root)];
      for (const hop of hops) steps.push({ ...hop, ops: opsFor(hop.label, graph.states.get(hop.from)!, graph.states.get(hop.to)!) });
      walks.push({ steps });
    }
  }
  return walks;
}

// The walks' operations, written once for the module and every mutant.
type Ops = { path: string; count: number };

function writeOps(walks: Walk[], out: string): Ops {
  const path = join(out, "walks.ops.jsonl");
  const lines: string[] = [];
  for (const walk of walks) for (const step of walk.steps) for (const op of step.ops) lines.push(JSON.stringify(op));
  writeFileSync(path, `${lines.join("\n")}\n`);
  return { path, count: lines.length };
}

// The lab's answers, one JSON line per operation. They stay text until
// `check` reads them: the walks reach every edge of the graph, so the
// answers run to millions. Only the module's file stays on disk, since each
// mutant's is as large.
function runLab(bin: string, ops: Ops, out: string, name: string, keep = true): string[] {
  const resultsPath = join(out, `${name}.results.jsonl`);
  const run = Bun.spawnSync([bin, ops.path, resultsPath], { stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) fail(2, `${name} exited ${run.exitCode}:\n${new TextDecoder().decode(run.stderr)}`);
  const results = readFileSync(resultsPath, "utf8").trim().split("\n");
  if (!keep) rmSync(resultsPath);
  if (results.length !== ops.count) fail(2, `${name} answered ${results.length} of ${ops.count} operations`);
  return results;
}

// The refinement mapping: what the model's next state says the real module,
// its plan, the screen, and the saved record must look like. `tamper` reads
// the module's waiting phase as working, to prove the checks can fail.
const phaseOf = (phase: string, tamper: boolean) =>
  ({ sending: "working", waiting: tamper ? "working" : "waiting", need_user: "need_user", idle: "idle" })[phase] ?? phase;

type Mismatch = { walk: number; step: number; label: string; path: string[]; field: string; model: unknown; real: unknown };

// `firstOnly` stops at the first mismatch, which is all a planted defect
// needs to be rejected.
function check(walks: Walk[], graph: Graph, results: string[], tamper: boolean, firstOnly = false): { mismatches: Mismatch[]; seen: Map<string, number> } {
  const mismatches: Mismatch[] = [];
  const seen = new Map<string, number>();
  let r = 0;
  walks.forEach((walk, w) => {
    if (firstOnly && mismatches.length > 0) return;
    let shown = "clear";
    let failed = false;
    walk.steps.forEach((step, i) => {
      const lines = results.slice(r, r + step.ops.length);
      r += step.ops.length;
      if (failed) return;
      const own = lines.map((line) => JSON.parse(line) as Result);
      seen.set(step.label, (seen.get(step.label) ?? 0) + 1);
      const s = graph.states.get(step.from)!;
      const t = graph.states.get(step.to)!;
      const expect = (field: string, model: unknown, real: unknown) => {
        if (failed || JSON.stringify(model) === JSON.stringify(real)) return;
        failed = true;
        mismatches.push({ walk: w, step: i, label: step.label, path: walk.steps.slice(0, i + 1).map((x) => x.label), field, model, real });
      };
      // The world changed; the module has not heard of it yet.
      if (own.length === 0) return;
      for (const result of own) if (result.error) expect("lab error", null, result.error);
      const last = own[own.length - 1]!;

      // The saved record, after every step that reaches the lab.
      expect("record says a send is in flight", t.savedInflight, last.disk?.ph === "sending");
      expect("record marks a clean exit", t.savedClean, last.disk?.clean ?? false);
      // A relaunch sends by itself only a question that waits on a send fx
      // could not make, so the record names that wait and no earlier one
      // (NotSentResendsOnRelaunch).
      if (t.alive && t.phase === "need_user") {
        expect("record waits on a send fx could not make", t.notSent, last.disk?.cause === "not_sent");
      }

      // A failure never resends at once (NoHotRetry); time, a relaunch, or
      // the user comes first. Every step that sends in the model sends here.
      const sent = own.some((result) => result.plan?.send);
      // A model picked during a sign-in resend answers that resend's
      // failure, so the request goes out at once (PickAnswersPoll).
      const pickAnswered = s.picked && s.polling && (step.label === "Respond" || step.label === "LocalFails");
      expect("send planned", (Sends.has(step.label) || pickAnswered) && t.inflight, sent);
      // A send leaves out the effort updates once the request dropped them,
      // and only then (DropsUpdatesOnce).
      const send = own.find((result) => result.plan?.send)?.plan?.send;
      if (send) expect("send without effort updates", t.dropped, send.no_effort_updates);
      // A billing signal sends a wait for credits once and a plan limit's
      // wait never (BillingWait.tla OncePerSignal, OnlyMatching).
      if (step.label === "HealPoll" && healingWait(s.attempt) !== "budget") {
        const second = healingWait(s.attempt) === "credits" ? own[1] : own[0];
        expect("billing signal sends nothing more", null, second?.plan?.send ?? null);
      }

      // A minute of silence before the first byte never clears a resend's
      // retry status (RetryStaysUntilAnswer).
      if (step.label === "Responding" && s.status === "retrying") {
        expect("status while the resend is silent", "retrying", own[0]!.plan?.status?.kind ?? "retrying");
      }

      // The status line, which a new process starts without.
      if (step.label === "Init" || step.label === "Relaunch" || step.label === "Continue") shown = "clear";
      for (const result of own) if (result.plan?.status) shown = result.plan.status.kind;
      // fx's own error replaces the question nobody can answer.
      if (step.label === "HostEnds" || t.phase === "done_failed") shown = "failed";
      if (!t.alive) shown = "none";
      expect("status", t.status, shown);

      const real = last.state;
      if (!t.alive) return;
      if (!Active.has(t.phase)) {
        // fx, not the module, ends a request nobody can answer (HostEnds);
        // a budgeted host ends inside the module with finish: "failed", and a
        // start at the crash-loop guard with finish: "crash_loop".
        const finish = t.phase === "done_ok"
          ? "succeeded"
          : t.phase === "done_cancel"
          ? "cancelled"
          : t.phase === "done_crash_loop"
          ? "crash_loop"
          : step.label === "HostEnds"
          ? null
          : "failed";
        expect("finished", finish ?? null, own.find((x) => x.plan?.finish)?.plan?.finish ?? null);
        expect("phase", "idle", real.phase);
        expect("record deleted", null, last.disk);
        return;
      }
      expect("phase", t.phase, phaseOf(real.phase, tamper));
      // Only a wait for a plan limit that resets by itself sends again on its
      // own at the reset, and only in the process that saw it.
      expect("sends again at the reset", t.planLimit === "heals", real.heals);
      if (t.phase === "need_user") {
        expect("waits on a plan limit or a budget", t.planLimit !== "none", real.need === "daily_limit" || real.need === "quota");
      }
      expect("attempt", t.attempt, Math.min(real.attempt, MaxAttempt));
      expect("flowing", t.flowing, real.flowing);
      expect("effort updates dropped", t.dropped, real.no_effort_updates);
      // The run of blocks is the module's streak while it counts blocks;
      // the model's saturates one past the resends.
      expect("blocks in a row", t.filterRun,
        real.streak_kind === "content_filter" ? Math.min(real.streak, FilterResends + 1) : 0);
      // A relaunch or continuation never opens a new question.
      if ((step.label === "Relaunch" || step.label === "Continue") && t.phase === "need_user") {
        expect("already waiting", true, s.phase === "need_user");
      }
    });
  });
  return { mismatches, seen };
}

function report(name: string, walks: Walk[], outcome: ReturnType<typeof check>): boolean {
  const steps = walks.reduce((sum, walk) => sum + walk.steps.length, 0);
  console.log(`${name}: ${walks.length} walks, ${steps} steps, ${outcome.mismatches.length} mismatching walks`);
  for (const m of outcome.mismatches.slice(0, 3)) {
    console.log(`  walk ${m.walk} step ${m.step} (${m.label}): ${m.field}: model ${JSON.stringify(m.model)}, module ${JSON.stringify(m.real)}`);
    console.log(`    path: ${m.path.join(" > ")}`);
  }
  return outcome.mismatches.length === 0;
}

const out = outDir("recovery-driver");
const started = performance.now();
const module = join(REPO_ROOT, "src", "core", "recovery", "recovery.zig");
const lab = buildLab(module, out, "recovery_lab");
const graph = await loadGraph(out);
const walks = [...edgeWalks(graph), ...randomWalks(graph, options.seed)];
const ops = writeOps(walks, out);
const results = runLab(lab, ops, out, "recovery_lab");
const outcome = check(walks, graph, results, false);
let ok = report("module", walks, outcome);
const coverage = [...outcome.seen.entries()].sort((a, b) => b[1] - a[1]).map(([label, count]) => `${label} ${count}`).join(", ");
console.log(`steps per action: ${coverage}`);

if (options.selfCheck) {
  // A tampered expectation: the mapping reads waiting as working.
  const tamperCaught = check(walks, graph, results, true, true).mismatches.length > 0;
  console.log(`self-check: tampered expectation ${tamperCaught ? "rejected" : "NOT rejected"}`);
  // Each mutant's answers take the place of the module's.
  results.length = 0;
  Bun.gc(true);
  // Planted defects in the module, each a line of recovery.zig changed.
  const source = readFileSync(module, "utf8");
  const mutants = [
    {
      name: "resends at once after a failure",
      target: "        else\n            waitAfter(state, failure, now_ms),\n        .too_long",
      planted: "        else\n            sendNow(state, now_ms, .{}),\n        .too_long",
    },
    {
      name: "asks for a sign-in when the gateway refuses a fresh login",
      target: "        .offline, .dropped, .unreadable, .server, .rate_limited, .refused => if (polled and !signed_in)",
      planted: "        .refused => askUser(state, .sign_in, now_ms),\n        .offline, .dropped, .unreadable, .server, .rate_limited => if (polled and !signed_in)",
    },
    {
      name: "opens a second sign-in when its own resend fails on the way",
      target: ".refused => if (polled and !signed_in)\n            waitForSignInAgain(state, now_ms)",
      planted: ".refused => if (polled and !signed_in)\n            waitAfter(state, failure, now_ms)",
    },
    {
      name: "never resends while waiting for a sign-in",
      target: "(if (now_ms >= state.wait_until_ms) poll(state, now_ms) else refresh(state, signInStatus(state, now_ms)))",
      planted: "(refresh(state, signInStatus(state, now_ms)))",
    },
    {
      name: "shows the retry status on a resend while waiting for a sign-in",
      target: "        .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates },\n        .status = show(state, signInStatus(state, now_ms)),",
      planted: "        .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates },\n        .status = show(state, retryingStatus(state)),",
    },
    {
      name: "hands a silent resend's status back to the thinking row, as fx did",
      target: "        .sending => if (state.polling)\n            refresh(state, signInStatus(state, now_ms))\n        else\n            .{},",
      planted: "        .sending => if (state.polling)\n            refresh(state, signInStatus(state, now_ms))\n        else if (state.shown != 0 and !state.flowing)\n            .{ .status = show(state, .{ .kind = .clear }) }\n        else\n            .{},",
    },
    {
      name: "resends every blocked reply",
      target: "if (state.streak > content_filter_resends) return askUser(state, .content_filter, now_ms);",
      planted: "if (state.streak > 200) return askUser(state, .content_filter, now_ms);",
    },
    {
      name: "asks the user at the first blocked reply",
      target: ".content_filter => resendAfterContentFilter(state, now_ms),",
      planted: ".content_filter => askUser(state, .content_filter, now_ms),",
    },
    {
      name: "keeps the content filter's count when the user continues",
      target: "    if (state.streak_kind == .content_filter) state.streak = 0;\n",
      planted: "",
    },
    {
      name: "ignores the crash-loop guard on start",
      target: "    if (stopsTurn(start.crashes)) {\n        state.* = .{};\n        return .{ .finish = .crash_loop };\n    }\n",
      planted: "",
    },
    {
      name: "shows a turn it continues after a restart as a retry",
      target: "    if (start.continues) return sendPlanned(state, now_ms);\n",
      planted: "",
    },
    {
      name: "sends the request again with the effort updates the provider refused",
      target: "        .no_fast = state.flags.no_fast,\n        .no_effort_updates = state.no_effort_updates,\n    };",
      planted: "        .no_fast = state.flags.no_fast,\n    };",
    },
    {
      name: "asks the user when a provider refuses the effort updates",
      target: ".rejected => if (failure.updates_refused and !state.no_effort_updates)",
      planted: ".rejected => if (false and failure.updates_refused and !state.no_effort_updates)",
    },
    {
      name: "ignores the retry budget on a budgeted host",
      target: "    return elapsed_ms +| delay_ms > budget_ms;",
      planted: "    return false and elapsed_ms +| delay_ms > budget_ms;",
    },
    {
      name: "keeps resending a capped request on its last own wait",
      target: "    if (state.scheduled_resends >= waits_ms.len) return finishFailed(state);\n    const delay_ms = waits_ms[state.scheduled_resends];",
      planted: "    const delay_ms = waits_ms[@min(state.scheduled_resends, waits_ms.len - 1)];",
    },
    {
      name: "waits its own backoff for a failure that names the provider's waits",
      target: "    if (failure.resend_waits_ms) |waits| return waitOnSchedule(state, failure, waits, now_ms);\n",
      planted: "",
    },
    {
      name: "drops a model picked during a sign-in resend when that resend fails",
      target: "    if (polled and answer == .model_picked) return answerPolledPick(state, failure, now_ms);\n",
      planted: "",
    },
    {
      name: "never sends a plan limit that resets by itself again on its own",
      target: "else if (state.heals and now_ms >= state.wait_until_ms)",
      planted: "else if (false and state.heals and now_ms >= state.wait_until_ms)",
    },
    {
      name: "sends a plan limit that does not reset by itself again on its own",
      target: "    state.heals = heals;\n",
      planted: "    state.heals = true;\n",
    },
    {
      name: "keeps a plan limit's own resend after the request was sent",
      target: "    state.heals = false;\n    state.budget = false;\n    state.attempt +|= 1;",
      planted: "    state.budget = false;\n    state.attempt +|= 1;",
    },
    {
      name: "never sends a wait for credits again when a request on its key works",
      target: "    if (state.phase != .need_user or state.need != .quota or !state.heals) return .{};\n    return sendAfterReset(state, now_ms);",
      planted: "    if (state.phase == state.phase) return .{};\n    return sendAfterReset(state, now_ms);",
    },
    {
      name: "sends a plan limit's wait on a billing signal",
      target: "    if (state.phase != .need_user or state.need != .quota or !state.heals) return .{};\n    return sendAfterReset(state, now_ms);",
      planted: "    if (state.phase != .need_user or !state.heals) return .{};\n    return sendAfterReset(state, now_ms);",
    },
    {
      name: "keeps the cause of a send fx could not make on a later question, as fx did",
      target: "    noteCause(state, .sign_in, null);\n    state.wait_until_ms = now_ms +| sign_in_poll_ms;",
      planted: "    state.wait_until_ms = now_ms +| sign_in_poll_ms;",
    },
  ];
  let mutantsCaught = true;
  mutants.forEach((mutant, index) => {
    if (!source.includes(mutant.target)) fail(2, `self-check: the target line for "${mutant.name}" is gone from recovery.zig`);
    const dir = join(out, `mutant-${index}`);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "recovery.zig"), source.replace(mutant.target, mutant.planted));
    const name = `recovery_lab_mutant_${index}`;
    const bin = buildLab(join(dir, "recovery.zig"), out, name);
    const caught = check(walks, graph, runLab(bin, ops, out, name, false), false, true).mismatches.length > 0;
    console.log(`self-check: module that ${mutant.name} ${caught ? "rejected" : "NOT rejected"}`);
    mutantsCaught &&= caught;
    // Bun frees a mutant's answers only on a full collection, and the next
    // mutant's answers are as large.
    Bun.gc(true);
  });
  ok = ok && mutantsCaught && tamperCaught;
}

console.log(`${ok ? "ok" : "FAIL"} in ${Math.round(performance.now() - started)} ms; output in ${out}`);
process.exit(ok ? 0 : 1);
