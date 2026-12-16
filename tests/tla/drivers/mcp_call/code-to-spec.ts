// Code to spec: runs event sequences through the real core, with faults,
// records each run as a JSON trace, and has TLC check that every trace is a
// behavior of McpCall and keeps its laws (TraceMcpCall.tla).
//
// Each trace starts in a new harness process. The scripted traces are the
// adversarial cases the design names. The random ones choose each event from
// what the core shows, mixed with every fault the model allows: a crash at
// any step (the process is killed), forged and revoked tokens, other
// versions, an answer delivered twice, late, or for a request that is gone or
// was never admitted, a disconnect at any stage, a lost reply, a context
// request with any token, version, and op, a call that
// found no room on its server, a queue or turn deadline at any step, an
// agent's turns starting and ending, and the bridge stopping or a command
// ending mid-call.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Harness, actFor, checkTlc, limitsOf, seededRandom, specFiles, toTla, type CheckedTlc, type Event, type Shown } from "./lib.ts";

const start = (token = "t1"): Event => ({ event: "started", token });
const stop: Event = { event: "stopped" };
const add = (token = "t2", owner = "child", agent = "a2", session = "s1"): Event => ({ event: "owner_added", owner, token, agent, session });
const remove = (owner = "child"): Event => ({ event: "owner_removed", owner });
const turn = (agent = "a2"): Event => ({ event: "turn_started", agent });
const turnEnd = (agent = "a2"): Event => ({ event: "turn_ended", agent });
const request = (token = "t1", version = 1): Event => ({ event: "request", token, version });
const ask = (op: string, token = "t1", version = 1): Event => ({ event: "context_request", token, version, op });
const allow = (id: number): Event => ({ event: "authorized", id, decision: "allow" });
const deny = (id: number): Event => ({ event: "authorized", id, decision: "deny" });
const needsTurn = (id: number): Event => ({ event: "authorized", id, decision: "needs_turn" });
const turnTimeout = (id: number): Event => ({ event: "turn_wait_timeout", id });
const finish = (id: number, outcome = "ok"): Event => ({ event: "call_finished", id, outcome });
const replied = (id: number, delivered = true): Event => ({ event: "reply_done", id, delivered });
const gone = (id: number): Event => ({ event: "client_gone", id });
const timeout = (id: number): Event => ({ event: "queue_timeout", id });
const crash: Event = { event: "crash" };

/// The adversarial cases, by name.
export const scripted: Record<string, Event[]> = {
  "a call from start to reply": [start(), request(), allow(0), finish(0), replied(0), gone(0)],
  "a denied call is answered once": [start(), request(), deny(0), replied(0), deny(0), finish(0)],
  "forged, revoked, and other-version requests are refused": [
    request(), start(), request("forged"), request("forged", 2), request("t1", 2), stop, request(), start("t2"), request("t1"), request("t2"),
  ],
  "a late allow for a withdrawn prompt starts nothing": [start(), request(), gone(0), allow(0), request()],
  "a result whose client left is dropped and logged": [start(), request(), allow(0), gone(0), finish(0, "ok"), request(), allow(1), gone(1), finish(1, "failed")],
  "duplicated answers are stale": [start(), request(), allow(0), allow(0), finish(0, "tool_error"), finish(0), replied(0), replied(0), gone(0)],
  "abandoned requests hold their slots": [start(), request(), request(), gone(0), request(), allow(0), request(), allow(1), finish(1), request()],
  "stopping mid-call lets work go and the next session drains it": [
    start(), request(), request(), allow(0), stop, request(), allow(1), start("t2"), request("t2"), finish(0, "ok"), request("t2"), finish(2), allow(2),
  ],
  "a command ends mid-call": [start(), add(), request("t2"), request("t2"), allow(0), remove(), request("t2"), finish(0, "ok"), allow(1), add("t2"), request("t2")],
  "a command keeps the session it was added in, and the next one gets its own": [
    start(), add("t2", "child", "a2", "s2"), request("t2"), allow(0), finish(0), replied(0), remove(), add("t2", "child", "a2", "s1"), request("t2"), remove(),
  ],
  "a command cannot take a token in use or register twice": [start(), add("t1"), add("t2", "main"), add("t2"), add("t1"), remove("main"), request("t2"), remove(), remove()],
  "a command's call is admitted with no shell call or turn, and runs": [start(), add(), request("t2"), allow(0), finish(0), replied(0), gone(0)],
  "a check that needs a person waits for its agent's turn and runs again when one starts": [
    start(), add(), request("t2"), needsTurn(0), turn("a1"), request("t2"), allow(1), turn(), allow(0), finish(1), replied(1), finish(0), replied(0),
  ],
  "a turn that starts while a check runs is not missed": [
    start(), add(), request("t2"), turn(), needsTurn(0), turnEnd(), needsTurn(0), turn(), turn(), deny(0), replied(0),
  ],
  "a request that waits for a turn holds no room, so the next allowed calls run": [
    start(), add(), request("t2"), request("t2"), request("t2"), needsTurn(0), allow(1), allow(2), finish(1), replied(1), finish(2), replied(2), gone(0),
  ],
  "a wait for a turn ends at its deadline, with its command, or with its client": [
    start(), add(), request("t2"), request("t2"), request("t2"), needsTurn(0), needsTurn(1), needsTurn(2), turnTimeout(0), turnTimeout(0), replied(0),
    gone(1), allow(1), remove(), replied(2), turnTimeout(2),
  ],
  "a crash mid-call starts the next process from nothing": [start(), request(), allow(0), crash, finish(0), start(), request(), allow(0), finish(0, "failed")],
  "a lost reply is logged": [start(), request(), allow(0), finish(0), replied(0, false), replied(0)],
  "answers for ids never issued are stale": [start(), allow(5), finish(7), replied(9), gone(3), request(), finish(1), allow(0)],
  "a third allowed call waits its turn and runs when a call ends": [
    start(), request(), request(), request(), allow(0), allow(1), allow(2), finish(0), replied(0), finish(1), finish(2), replied(1), replied(2),
  ],
  "the queue runs requests in the order they came, not the order they were allowed": [
    start(), request(), request(), request(), request(), allow(0), allow(1), allow(3), allow(2), finish(0), replied(0), finish(1), replied(1), finish(2), finish(3),
  ],
  "a call that found no room on its server replies busy and frees its room": [
    start(), request(), request(), request(), allow(0), allow(1), allow(2), finish(0, "busy"), replied(0), gone(1), finish(1, "busy"), finish(2), replied(2),
  ],
  "a request that waits too long hears busy, and its timeout comes once": [
    start(), request(), request(), request(), allow(0), allow(1), allow(2), timeout(2), timeout(2), replied(2), timeout(0), finish(0), replied(0),
  ],
  "a client that leaves while it waits frees its place": [
    start(), request(), request(), request(), request(), allow(0), allow(1), allow(2), allow(3), gone(2), finish(0), replied(0), finish(3), request(), request(),
  ],
  "stopping lets waiting requests go with ended": [
    start(), request(), request(), request(), allow(0), allow(1), allow(2), stop, replied(2), finish(0), finish(1, "busy"), replied(2),
  ],
  "a command's end lets its waiting requests go": [
    start(), add(), request("t2"), request("t2"), request("t2"), allow(0), allow(1), allow(2), remove(), replied(2), finish(0, "failed"), finish(1, "ok"),
  ],
  "a context request is answered at once with its owner's session, even with a full table, and starts nothing": [
    start(), add("t2", "child", "a2", "s2"), request(), request(), request("t2"), request("t2"), request("t2"), ask("info", "t2"), ask("hello"),
    ask("status", "t2"), ask("status", "t2"), allow(0), ask("info", "t2"),
  ],
  "a refused context request changes nothing": [
    ask("status"), start(), ask("status", "forged"), ask("status", "forged", 2), ask("status", "t1", 2), add(), remove(), ask("status", "t2"), ask("info", "t2"),
  ],
  "a status goes with its command, a stop, and a crash": [
    start(), add(), ask("status", "t2"), ask("status"), remove(), add(), ask("hello", "t2"), stop, start(), ask("info"), ask("status"), crash, start(), ask("info"),
  ],
  "the bridge refuses a request only when it holds its most entries": [
    start(), request(), request(), request(), request(), request(), deny(0), request(), replied(0), request(),
  ],
};

function pick<T>(random: () => number, items: T[]): T {
  return items[Math.floor(random() * items.length)]!;
}

/// One random event, chosen from what the core shows now.
function randomEvent(random: () => number, shown: Shown, previous: Event | undefined): Event {
  const ids = shown.entries.map((e) => e.id);
  const anyId = () => (ids.length > 0 && random() < 0.75 ? pick(random, ids) : Math.floor(random() * (shown.next + 2)));
  const mainToken = shown.registered.find((r) => r.owner === "main")?.token;
  const childToken = shown.registered.find((r) => r.owner === "child")?.token;
  const token = () => {
    const roll = random();
    if (roll < 0.5 && mainToken) return mainToken;
    if (roll < 0.7 && childToken) return childToken;
    if (roll < 0.85) return pick(random, ["t1", "t2"]);
    return "forged";
  };
  const roll = random();
  if (previous && previous.event !== "crash" && roll < 0.05) return previous;
  if (!shown.open && roll < 0.35) return start(pick(random, ["t1", "t2"]));
  if (roll < 0.28) {
    const version = random() < 0.9 ? 1 : 2;
    return random() < 0.75 ? request(token(), version) : ask(pick(random, ["hello", "info", "status"]), token(), version);
  }
  if (roll < 0.42) {
    const decision = random();
    return decision < 0.6 ? allow(anyId()) : decision < 0.8 ? deny(anyId()) : needsTurn(anyId());
  }
  if (roll < 0.56) return finish(anyId(), pick(random, ["ok", "ok", "tool_error", "failed", "busy"]));
  if (roll < 0.65) return replied(anyId(), random() < 0.85);
  if (roll < 0.72) return gone(anyId());
  if (roll < 0.76) return timeout(anyId());
  if (roll < 0.79) return turnTimeout(anyId());
  if (roll < 0.82) return add(pick(random, ["t1", "t2"]), random() < 0.9 ? "child" : "main", pick(random, ["a1", "a2"]), pick(random, ["s1", "s2"]));
  if (roll < 0.87) return turn(pick(random, ["a1", "a2"]));
  if (roll < 0.92) return turnEnd(pick(random, ["a1", "a2"]));
  if (roll < 0.95) return remove(random() < 0.9 ? "child" : "main");
  if (roll < 0.97) return stop;
  if (roll < 0.99) return start(pick(random, ["t1", "t2"]));
  return crash;
}

export type CodeToSpecResult = {
  traces: number;
  steps: number;
  crashes: number;
  tracesPath: string;
  tlc: CheckedTlc;
};

/// Runs the traces through `bin` and checks them with `cfgName` from
/// `cfgText` (TraceMcpCall.cfg by default).
export async function codeToSpec(options: {
  bin: string;
  dir: string;
  seed: number;
  randomTraces: number;
  maxLength: number;
  cfgName?: string;
  cfgText?: string;
}): Promise<CodeToSpecResult> {
  const random = seededRandom(options.seed);
  const files = specFiles();
  const cfgName = options.cfgName ?? "TraceMcpCall.cfg";
  if (options.cfgText) files[cfgName as keyof typeof files] = options.cfgText;
  const harness = await Harness.start(options.bin, limitsOf(files[cfgName as keyof typeof files]!));
  const traces: { name: string; states: Record<string, unknown>[] }[] = [];
  let steps = 0;
  const record = async (name: string, next: (shown: Shown, previous: Event | undefined) => Event | null) => {
    await harness.crash();
    const states: Record<string, unknown>[] = [{ ...harness.last, act: { name: "Init" } }];
    let previous: Event | undefined;
    for (let event = next(harness.last, previous); event; event = next(harness.last, previous)) {
      const shown = await harness.send(event);
      states.push({ ...shown, act: actFor(event) });
      steps += 1;
      previous = event;
    }
    traces.push({ name, states });
  };
  try {
    for (const [name, events] of Object.entries(scripted)) {
      let at = 0;
      await record(name, () => events[at++] ?? null);
    }
    for (let i = 0; i < options.randomTraces; i += 1) {
      const length = 2 + Math.floor(random() * (options.maxLength - 1));
      let at = 0;
      await record(`random ${i + 1} (seed ${options.seed})`, (shown, previous) => (at++ < length ? randomEvent(random, shown, previous) : null));
    }
  } finally {
    await harness.close();
  }

  mkdirSync(options.dir, { recursive: true });
  const tracesPath = join(options.dir, "traces.json");
  writeFileSync(tracesPath, `${JSON.stringify(traces, null, 1)}\n`);
  const data = [
    "---- MODULE TraceData ----",
    "EXTENDS Sequences",
    "Traces == <<",
    traces.map((trace) => `  \\* ${trace.name}\n  ${toTla(trace.states)}`).join(",\n"),
    ">>",
    "====",
    "",
  ].join("\n");
  const tlc = await checkTlc(join(options.dir, "tlc"), "TraceMcpCall", cfgName, { ...files, "TraceData.tla": data });
  return { traces: traces.length, steps, crashes: harness.crashes, tracesPath, tlc };
}
