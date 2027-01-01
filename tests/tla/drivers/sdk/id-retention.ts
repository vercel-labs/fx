#!/usr/bin/env bun
// Walks the durable core's id bookkeeping along the TLC state graph of
// tests/tla/sdk/IdRetention.tla, and checks after every step that the code
// knows each message id as the model does.
//
//   bun tests/tla/drivers/sdk/id-retention.ts [--walks N] [--seed S] [--verbose]
//   bun tests/tla/drivers/sdk/id-retention.ts --self-check
//
// The driver runs TLC on IdRetention-drive.cfg, the fix, to get the graph. Each walk
// opens one session log on a real memory() durability and writes to it what
// libfx writes there: the sender's input entries from `messageEntries`, the
// records a harness writes with their marks, and checkpoints from
// `checkpointEntry`. Before each checkpoint it writes 256 more turns, so no id
// of the model stays in the checkpoint's ordered list and every one it keeps
// is in `older`. After each step it folds the log with `foldSessionLog` and
// reads, for each id, whether the session took it and as which kind, whether
// a turn holds it, and whether it waits with its input.
//
// --self-check walks the same graph with a bug planted in what the driver
// writes, and each walk must fail: `forget` drops `older` from each
// checkpoint, as libfx did; `held-in-older` puts held steers in it; and
// `steers-as-prompts` drops `olderSteers`.
//
// Nothing here starts fx or reaches the network. Exits 1 when a walk leaves
// the model, or when --self-check finds a planted bug the walk misses.
import { isDeepStrictEqual } from "node:util";
import { join } from "node:path";
import { TLA_ROOT, outDir, runTlc } from "../lib/tlc";
import { loadGraph, walkGraph } from "../graph.mjs";
import { checkpointEntry, earlyStart, foldSessionLog, memory, messageEntries } from "../../../../sdk/durable.js";

const args = process.argv.slice(2);
const option = (name: string, fallback: string) => {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? args[index + 1] : fallback;
};
const walks = Number(option("walks", "200"));
const seed = Number(option("seed", "1"));
const verbose = args.includes("--verbose");
const selfCheck = args.includes("--self-check");

// The ids in IdRetention-drive.cfg; an id names its kind.
const ids = ["p1", "s1"];
const kindOf = (id: string) => (id.startsWith("s") ? "steer" : "prompt");
// Turns written before each checkpoint, as many as a checkpoint lists in
// order (`recentIdsKept` in sdk/durable.js).
const fillers = 256;
const sessionId = "id-retention";

type Act = [string, ...string[]];
type ModelState = Record<string, any>;
type Mutation = "none" | "forget" | "held-in-older" | "steers-as-prompts";

// What the model shows of each id.
function modelView(state: ModelState): string {
  const has = (set: string[], id: string) => set.includes(id);
  const view: Record<string, unknown> = {};
  for (const id of ids) {
    const taken = has(state.consumed, id) || has(state.older, id);
    if (!has(state.sent, id)) view[id] = { st: "unsent" };
    else if (has(state.held, id)) view[id] = { st: "held" };
    else if (taken) view[id] = { st: "taken", kind: kindOf(id) };
    else if (has(state.visible, id)) view[id] = { st: "pending", blank: has(state.blank, id) };
    else view[id] = { st: "unknown" };
  }
  return JSON.stringify(view);
}

// Seeded, so a failing walk can be run again.
function randomFrom(start: number) {
  let value = start >>> 0;
  return () => {
    value = (value + 0x6d2b79f5) >>> 0;
    let mixed = Math.imul(value ^ (value >>> 15), 1 | value);
    mixed ^= mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed);
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296;
  };
}

async function openWalk(mutation: Mutation) {
  const backend = await memory().create();
  const log = await backend.session(sessionId);
  const sent = new Set<string>();
  const problems: string[] = [];
  let head: string | null = null;
  let key = 0;
  const fold = async () => foldSessionLog(await log.read());
  const record = async (marks: object[]) => {
    head = await log.append({ k: "record", a: head, key: `walk:${key++}`, data: "", marks });
  };
  const pendingInput = (state: any, id: string) => state.unconsumed.find((input: any) => input.messageId === id);
  const send = async (id: string) => {
    const message = { type: kindOf(id), messageId: id, input: `text of ${id}`, agent: "default", sessionId };
    for (const entry of messageEntries(await fold(), message)) await log.append(entry);
    sent.add(id);
  };
  const perform = async (act: Act) => {
    const [name, id] = act;
    const state = await fold();
    switch (name) {
      case "Send":
      case "Retry":
        await send(id);
        break;
      case "Deliver":
        // A worker acts only on a delivery whose input the log knows.
        if (!state.inputKeys.has(`${kindOf(id)}:${id}`) && !state.taken(id)) problems.push(`a delivery of ${id} finds it unknown`);
        break;
      case "LookAgain":
        // The worker writes no input of its own: it only asks whether a
        // turn can start before its claim lands.
        earlyStart(state);
        break;
      case "Start":
        if (!pendingInput(state, id)) problems.push(`${id} is not pending when its turn starts`);
        await record([{ start: id }]);
        break;
      case "Accept":
        if (!pendingInput(state, id)) problems.push(`${id} is not pending when the turn accepts it`);
        await record([{ accepted: id }]);
        break;
      case "Place":
        await record([{ placed: id }]);
        break;
      case "Withdraw":
        await record([{ withdrawn: id }]);
        break;
      case "Checkpoint": {
        for (let filler = 0; filler < fillers; filler += 1) await record([{ start: `fill-${key}` }]);
        const entry: any = checkpointEntry(await fold(), { through: head, data: "", lease: null });
        if (mutation === "forget") {
          delete entry.older;
          delete entry.olderSteers;
        } else if (mutation === "held-in-older" && entry.held?.length > 0) {
          entry.older = [...new Set([...(entry.older ?? []), ...entry.held])].sort();
          entry.olderSteers = [...new Set([...(entry.olderSteers ?? []), ...entry.held])].sort();
        } else if (mutation === "steers-as-prompts") {
          delete entry.olderSteers;
        }
        await log.append(entry);
        break;
      }
      default:
        problems.push(`no step named ${name}`);
    }
  };
  const settle = async () => {
    const state = await fold();
    const view: Record<string, unknown> = {};
    for (const id of ids) {
      const input = pendingInput(state, id);
      if (!sent.has(id)) view[id] = { st: "unsent" };
      else if (state.heldIds.includes(id)) view[id] = { st: "held" };
      else if (state.taken(id)) view[id] = { st: "taken", kind: state.consumedKind(id) };
      else if (input) view[id] = { st: "pending", blank: input.input === undefined };
      else view[id] = { st: "unknown" };
    }
    return view;
  };
  return { perform, settle, close: async () => {}, problems };
}

async function walk(graph: any, mutation: Mutation, walkCount: number) {
  return walkGraph({
    graph,
    walks: walkCount,
    random: randomFrom(seed),
    autoActs: new Set(),
    nameOf: (act: Act) => act[0],
    sameAct: (a: Act, b: Act) => isDeepStrictEqual(a, b),
    label: (act: Act) => act.join(":"),
    view: modelView,
    open: () => openWalk(mutation),
    verbose,
  });
}

const dir = outDir("id-retention");
const config = "IdRetention-drive.cfg";
const run = await runTlc(dir, "IdRetention", config, ["IdRetention.tla", config], join(TLA_ROOT, "sdk"), ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
if (run.exitCode !== 0) {
  console.error(run.output);
  throw new Error(`TLC failed on ${config}; its log is in ${dir}`);
}
const graph = await loadGraph(join(dir, "graph.dot"));

if (!selfCheck) {
  await walk(graph, "none", walks);
} else {
  // walkGraph reports a walk that left the model through process.exitCode.
  let missed = 0;
  for (const mutation of ["forget", "held-in-older", "steers-as-prompts"] as const) {
    process.exitCode = 0;
    await walk(graph, mutation, walks);
    const caught = process.exitCode === 1;
    console.log(`self-check ${mutation}: ${caught ? "caught" : "MISSED"}`);
    if (!caught) missed += 1;
  }
  process.exitCode = missed > 0 ? 1 : 0;
}
