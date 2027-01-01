// Spec to code: replays every transition of McpCall's TLC state graph
// against the real core through the harness, and after every step checks that
// what the core shows (abstract(state) and the step's effects) equals the
// model's state.
//
// A graph state is the core's variables plus `out` and `act`, the effects and
// event of the step that reached it. No action reads `out` or `act`, so a
// state's successors depend only on its core variables, and two graph edges
// with the same source core and the same event are the same transition. The
// sweep checks that claim on the graph (every such pair must lead to one
// target) and then takes each distinct transition once: complete coverage of
// the model's transition relation, in far fewer steps than its raw edges.
//
// The walk starts a fresh harness, takes an untaken transition from where it
// stands when there is one, and otherwise takes the cheapest route to the
// nearest core state with an untaken transition. A Crash transition kills the
// harness process and starts a new one, which costs about as much as 200
// steps, so routes avoid Crash unless it saves more, and each core state
// takes its own Crash last. Every transition is
// taken, so coverage is complete or the run fails.
import { createReadStream, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { createInterface } from "node:readline";
import { gunzipSync, gzipSync } from "node:zlib";
import { parseValue } from "../graph.mjs";
import { Harness, canonical, coreOf, eventFor, shownOf, type Act, type Limits } from "./lib.ts";

type Transition = { index: number; key: string; fromIdx: number; toIdx: number; from: string; to: string; act: Act; expected: string };
type SavedPlan = {
  version: 1;
  states: number;
  edges: number;
  zero: number;
  initShown: string;
  conflict: null | { act: Act; first: string; second: string };
  cores: string[];
  transitions: [number, number, Act, string][];
};
type Plan = {
  states: number;
  edges: number;
  zero: number;
  initShown: string;
  transitions: Transition[];
  outgoing: Transition[][];
  conflict: null | { act: Act; first: string; second: string };
  cores: string[];
  /// Shortest non-Crash distance and parent edge from `zero` to every core state.
  zeroDistance: Int32Array;
  zeroParent: Int32Array;
  zeroParentEdge: Int32Array;
};

export type SpecToCodeResult = {
  states: number;
  edges: number;
  coreStates: number;
  transitions: number;
  steps: number;
  crashes: number;
  failure: null | { path: string[]; expected: string; shown: string };
};

function label(act: Act): string {
  const { name, ...rest } = act as Record<string, unknown> & { name: string };
  const args = Object.values(rest).map((v) => String(v)).join(",");
  return args ? `${name}(${args})` : name;
}

const plans = new Map<string, Promise<Plan>>();

/// Parses a TLC DOT state graph into a deduplicated, serializable plan.
async function parseDot(graphPath: string): Promise<SavedPlan> {
  if (!existsSync(graphPath)) throw new Error(`${graphPath} is missing; run model check first`);
  const unescape = (text: string) => text.replace(/\\(.)/g, (_, char: string) => (char === "n" ? "\n" : char));
  const coreKey = new Map<string, string>();
  const actKey = new Map<string, string>();
  const shownKey = new Map<string, string>();
  const acts = new Map<string, Act>();
  let init: string | null = null;
  let states = 0;

  // Pass 1: read node records without retaining the full edge set in memory.
  for await (const line of createInterface({ input: createReadStream(graphPath, { encoding: "utf8" }), crlfDelay: Infinity })) {
    const node = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"/.exec(line);
    if (!node) continue;
    const [, id, text] = node;
    const state: Record<string, unknown> = {};
    for (const entry of unescape(text!).split(/\n(?=\/\\ )/)) {
      const match = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (match) state[match[1]!] = parseValue(match[2]!.trim());
    }
    states += 1;
    coreKey.set(id!, canonical(coreOf(state)));
    actKey.set(id!, canonical(state.act));
    shownKey.set(id!, canonical(shownOf(state)));
    acts.set(id!, state.act as Act);
    const act = state.act as { name?: string } | unknown[];
    if ((!Array.isArray(act) && act?.name === "Init") || (Array.isArray(act) && act[0] === "Init")) init = id!;
  }
  if (!init) throw new Error("the graph has an initial state");

  // Pass 2: stream edges and deduplicate directly by (fromCore, act).
  const byKey = new Map<string, { key: string; from: string; to: string; act: Act; expected: string }>();
  const outgoing = new Map<string, { key: string; from: string; to: string; act: Act; expected: string }[]>();
  let edges = 0;
  let conflict: SavedPlan["conflict"] = null;
  for await (const line of createInterface({ input: createReadStream(graphPath, { encoding: "utf8" }), crlfDelay: Infinity })) {
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)"/.exec(line);
    if (!edge) continue;
    const [, fromId, toId] = edge;
    edges += 1;
    const act = acts.get(toId!)!;
    const from = coreKey.get(fromId!)!;
    const key = `${from}|${actKey.get(toId!)!}`;
    const expected = shownKey.get(toId!)!;
    const known = byKey.get(key);
    if (known) {
      if (known.expected !== expected && !conflict) conflict = { act, first: known.expected, second: expected };
      continue;
    }
    const transition = { key, from, to: coreKey.get(toId!)!, act, expected };
    byKey.set(key, transition);
    if (!outgoing.has(from)) outgoing.set(from, []);
    outgoing.get(from)!.push(transition);
  }
  const zeroCore = coreKey.get(init)!;
  const initShown = shownKey.get(init)!;
  // A fixed order, with each core state's Crash last, so the harness
  // restarts once per core state.
  for (const list of outgoing.values()) {
    list.sort((a, b) => Number(a.act.name === "Crash") - Number(b.act.name === "Crash") || (a.key < b.key ? -1 : 1));
  }
  const cores: string[] = [];
  const coreIndex = new Map<string, number>();
  const indexOf = (core: string): number => {
    let idx = coreIndex.get(core);
    if (idx === undefined) {
      idx = cores.length;
      cores.push(core);
      coreIndex.set(core, idx);
    }
    return idx;
  };
  for (const core of outgoing.keys()) indexOf(core);
  const zero = indexOf(zeroCore);
  const transitions: [number, number, Act, string][] = [];
  for (const list of outgoing.values()) {
    for (const t of list) {
      transitions.push([indexOf(t.from), indexOf(t.to), t.act, t.expected]);
    }
  }
  return { version: 1, states, edges, zero, initShown, conflict, cores, transitions };
}

function hydratePlan(saved: SavedPlan): Plan {
  const n = saved.cores.length;
  const outgoing: Transition[][] = Array.from({ length: n }, () => []);
  const transitions: Transition[] = new Array(saved.transitions.length);
  for (let i = 0; i < saved.transitions.length; i += 1) {
    const [fromIdx, toIdx, act, expected] = saved.transitions[i]!;
    const from = saved.cores[fromIdx]!;
    const to = saved.cores[toIdx]!;
    const t: Transition = { index: i, key: `${fromIdx}|${i}`, fromIdx, toIdx, from, to, act, expected };
    transitions[i] = t;
    outgoing[fromIdx]!.push(t);
  }
  // One BFS from zero for non-Crash paths after a Crash or restart.
  const zeroDistance = new Int32Array(n).fill(-1);
  const zeroParent = new Int32Array(n).fill(-1);
  const zeroParentEdge = new Int32Array(n).fill(-1);
  zeroDistance[saved.zero] = 0;
  const queue = new Int32Array(n);
  let head = 0;
  let tail = 0;
  queue[tail++] = saved.zero;
  while (head < tail) {
    const u = queue[head++]!;
    const nextDist = zeroDistance[u]! + 1;
    for (const t of outgoing[u]!) {
      if (t.act.name === "Crash") continue;
      const v = t.toIdx;
      if (zeroDistance[v] !== -1) continue;
      zeroDistance[v] = nextDist;
      zeroParent[v] = u;
      zeroParentEdge[v] = t.index;
      queue[tail++] = v;
    }
  }
  return {
    states: saved.states,
    edges: saved.edges,
    zero: saved.zero,
    initShown: saved.initShown,
    transitions,
    outgoing,
    conflict: saved.conflict,
    cores: saved.cores,
    zeroDistance,
    zeroParent,
    zeroParentEdge,
  };
}

/// Deduplicates the DOT graph at `dotPath` and writes a compact gzipped plan
/// to `planPath`, so parallel CI jobs do not transfer or re-parse gigabytes of DOT.
export async function exportGraphPlan(dotPath: string, planPath: string): Promise<{ states: number; edges: number; coreStates: number; transitions: number; bytes: number }> {
  const saved = await parseDot(dotPath);
  const gz = gzipSync(Buffer.from(JSON.stringify(saved)));
  mkdirSync(dirname(planPath), { recursive: true });
  writeFileSync(planPath, gz);
  return {
    states: saved.states,
    edges: saved.edges,
    coreStates: saved.cores.length,
    transitions: saved.transitions.length,
    bytes: gz.length,
  };
}

/// The distinct transitions of the graph at `graphPath` (either a `.plan.json.gz`
/// or a `.dot` file), built once per graph and shared by every sweep.
function planFor(graphPath: string): Promise<Plan> {
  let plan = plans.get(graphPath);
  if (!plan) {
    plan = (async () => {
      if (!existsSync(graphPath)) throw new Error(`${graphPath} is missing; run model check first`);
      const saved = graphPath.endsWith(".json.gz")
        ? (JSON.parse(gunzipSync(readFileSync(graphPath)).toString("utf8")) as SavedPlan)
        : await parseDot(graphPath);
      return hydratePlan(saved);
    })();
    plans.set(graphPath, plan);
  }
  return plan;
}

/// Replays the graph at `graphPath` against the core in `bin`, run with the
/// limits of the config that wrote the graph.
export async function specToCode(bin: string, graphPath: string, limits: Limits): Promise<SpecToCodeResult> {
  const plan = await planFor(graphPath);
  const n = plan.cores.length;
  const taken = new Uint8Array(plan.transitions.length);
  const untaken = new Int32Array(n);
  for (let u = 0; u < n; u += 1) untaken[u] = plan.outgoing[u]!.length;
  let steps = 0;
  const result = (crashes: number, failure: SpecToCodeResult["failure"]): SpecToCodeResult => ({
    states: plan.states, edges: plan.edges, coreStates: n, transitions: plan.transitions.length, steps, crashes, failure,
  });
  if (plan.conflict) {
    return result(0, { path: [`model: ${label(plan.conflict.act)} from one core state reaches two states`], expected: plan.conflict.first, shown: plan.conflict.second });
  }

  // The cheapest route from `from` to the nearest core state with an untaken
  // transition, or null when every transition is taken. A route either
  // avoids crashes or starts with one and continues from the zero state; a
  // harness restart costs about as much as 200 steps. A graph whose config
  // leaves Crash out (MCQueue.cfg) has no Crash to take, so its route starts
  // with a plain restart of the harness, which must show the zero state.
  type Route = { restart: boolean; steps: Transition[] };
  const crashCost = 200;
  const zero = plan.zero;
  const bfsSeen = new Int32Array(n);
  const bfsDist = new Int32Array(n);
  const bfsParent = new Int32Array(n);
  const bfsEdge = new Int32Array(n);
  const bfsQueue = new Int32Array(n);
  let bfsStamp = 0;

  const reconstruct = (start: number, target: number, parent: Int32Array, parentEdge: Int32Array): Transition[] => {
    const rev: Transition[] = [];
    for (let v = target; v !== start; v = parent[v]!) {
      rev.push(plan.transitions[parentEdge[v]!]!);
    }
    rev.reverse();
    return rev;
  };

  const nearest = (source: number): Route | null => {
    let bestZero = -1;
    let bestZeroDist = Infinity;
    for (let v = 0; v < n; v += 1) {
      if (untaken[v]! === 0) continue;
      const d = plan.zeroDistance[v]!;
      if (d >= 0 && d < bestZeroDist) {
        bestZero = v;
        bestZeroDist = d;
      }
    }
    const maxDirect = bestZero >= 0 ? crashCost + bestZeroDist : Infinity;

    // Bounded single-source BFS from `source` along non-Crash edges, stopping
    // after the first layer that contains a state with an untaken transition.
    bfsStamp += 1;
    let head = 0;
    let tail = 0;
    bfsSeen[source] = bfsStamp;
    bfsDist[source] = 0;
    bfsQueue[tail++] = source;
    let bestDirect = -1;
    let bestDirectDist = maxDirect;
    while (head < tail) {
      const u = bfsQueue[head++]!;
      const d = bfsDist[u]!;
      if (d >= bestDirectDist) break;
      const nextDist = d + 1;
      for (const t of plan.outgoing[u]!) {
        if (t.act.name === "Crash") continue;
        const v = t.toIdx;
        if (bfsSeen[v] === bfsStamp) continue;
        bfsSeen[v] = bfsStamp;
        bfsDist[v] = nextDist;
        bfsParent[v] = u;
        bfsEdge[v] = t.index;
        if (untaken[v]! > 0) {
          if (nextDist < bestDirectDist || (nextDist === bestDirectDist && (bestDirect < 0 || v < bestDirect))) {
            bestDirect = v;
            bestDirectDist = nextDist;
          }
        }
        if (nextDist < bestDirectDist) {
          bfsQueue[tail++] = v;
        }
      }
    }

    if (bestDirect >= 0) {
      return { restart: false, steps: reconstruct(source, bestDirect, bfsParent, bfsEdge) };
    }
    if (bestZero < 0) return null;
    const fromZero = reconstruct(zero, bestZero, plan.zeroParent, plan.zeroParentEdge);
    const crash = plan.outgoing[source]!.find((t) => t.act.name === "Crash");
    return crash ? { restart: false, steps: [crash, ...fromZero] } : { restart: true, steps: fromZero };
  };

  const harness = await Harness.start(bin, limits);
  if (canonical(harness.last) !== plan.initShown) {
    await harness.close();
    return result(0, { path: ["start"], expected: plan.initShown, shown: canonical(harness.last) });
  }
  let current = zero;
  const path: string[] = [];
  const take = async (t: Transition): Promise<SpecToCodeResult["failure"]> => {
    path.push(label(t.act));
    if (path.length > 40) path.shift();
    const shown = canonical(await harness.send(eventFor(t.act)));
    steps += 1;
    if (shown !== t.expected) return { path: [...path], expected: t.expected, shown };
    if (!taken[t.index]) {
      taken[t.index] = 1;
      untaken[t.fromIdx] = untaken[t.fromIdx]! - 1;
    }
    current = t.toIdx;
    return null;
  };
  try {
    for (;;) {
      const here = plan.outgoing[current]!.find((t) => !taken[t.index]);
      if (here) {
        const failure = await take(here);
        if (failure) return result(harness.crashes, failure);
        continue;
      }
      const route = nearest(current);
      if (!route) break;
      if (route.restart) {
        path.push("restart");
        await harness.crash();
        if (canonical(harness.last) !== plan.initShown) return result(harness.crashes, { path: [...path], expected: plan.initShown, shown: canonical(harness.last) });
        current = zero;
      }
      for (const t of route.steps) {
        const failure = await take(t);
        if (failure) return result(harness.crashes, failure);
      }
    }
  } finally {
    await harness.close();
  }
  const missed = taken.reduce((sum, flag) => sum + (flag ? 0 : 1), 0);
  if (missed > 0) return result(harness.crashes, { path: [`${missed} transitions were never taken`], expected: "all", shown: String(plan.transitions.length - missed) });
  return result(harness.crashes, null);
}
