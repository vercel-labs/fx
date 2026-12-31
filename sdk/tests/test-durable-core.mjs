// The durable core with a harness that is not fx: a scripted agent whose
// turns are a few steps, each stored as one record. It shows the contract
// `createDurableAgentFactory` documents is all a harness needs, and is the
// smallest example of one.
//
//   node sdk/tests/test-durable-core.mjs [memory|local|world|queue]
//
// LIBFX_TEST_ONLY=<part of a name> runs only the tests whose names contain it.
import { strict as assert } from "node:assert";
import { AsyncLocalStorage } from "node:async_hooks";
import { spawn } from "node:child_process";
import { getEventListeners } from "node:events";
import { mkdtemp, readdir, readFile, rm, symlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { checkpointEntry, createDurableAgentFactory, extendLogView, foldSessionLog, handoffEntries, memory, messageEntries, wakeHandler } from "../durable.js";
import { world } from "../durable/world.mjs";
import { createFxEngine, engineInternals } from "../engine.js";
import { holdWrites } from "./hold-writes.mjs";
import { burstHarness, burstWord, slowChunkWrites, watchStreamWrites } from "./ui-order-fixtures.mjs";

const durabilityKind = process.argv[2] || "memory";
const { local } = durabilityKind === "local" ? await import("../durable/local.mjs") : {};
// "world": the app's own World through world(); see app-world.mjs.
const { appWorldAt, closeAppWorlds } = durabilityKind === "world" ? await import("./app-world.mjs") : {};
// "queue": a World whose queue delivers as Vercel Queues does, which shows
// whether a worker lives, so leases are held without renewals; see
// queue-world.mjs.
const { queueWorldAt, closeQueueWorlds } = durabilityKind === "world" || durabilityKind === "queue" ? await import("./queue-world.mjs") : {};
// "world" also restarts an app whose World recovers its runs at startup; see
// restarted-world.mjs.
const { restartedWorldAt } = durabilityKind === "world" ? await import("./restarted-world.mjs") : {};
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const dirs = [];
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// Every step any harness session ran, as `turnId:step`.
const ran = [];
// Every turn a harness session was asked to start, by id.
const prompted = [];
// Inputs whose first prompt throws, as a harness that cannot run does, and
// whose first turn stops under them, as one whose engine exited does.
const flaky = new Set(["flaky"]);
const stopping = new Set(["halting"]);
// An input whose engine stops every time it starts it, and one whose engine
// stops right after the turn's end lands.
const doomed = "doomed";
const stopsAfterEnd = new Set(["omega"]);
// An input whose engine dies on each of its first two starts, then answers
// with the crash-loop guard's error, as fx does on the third crash.
const crashing = "crashing";
const crashStarts = new Map();
// How many times a harness was asked to resume a turn, and for each resume
// its turn and whether the resume followed a deadline cut-off.
const resumes = { count: 0, calls: [] };
// An input whose step is cut off at the deadline each time it runs. Its
// harness counts a crash for each resume that does not follow a cut-off, as
// fx counts a death, and the third ends the turn with the guard's error.
const cutting = "cutting";
const crashedResumes = new Map();
// An input whose engine stops each time it continues its started turn unless
// the turn is being cancelled, one whose engine stops even then, and one
// whose end record is still landing when its engine stops.
const brittle = "brittle";
const shattered = "shattered";
// An input whose engine stops under its turn the first time it runs it.
const stall = "stall";
const stallsOnce = new Set([stall]);
const endsLate = new Set(["late"]);
// An input whose turn ends with an error whose message is not ASCII.
const faulting = "faulty";
const faultMessage = "ünïcode 😀 中 failed";
// How many engines the scripted harness opened and closed, how long each
// takes to close, and a promise each open waits for while a test holds it.
const opened = { count: 0 };
const closed = { count: 0 };
const closeDelay = { ms: 0 };
const settledDelay = { ms: 0 };
const openHold = { until: null };
const harnessStopped = (message) => Object.assign(new Error(message), { code: "FX_HARNESS_STOPPED" });
// Steps that wait until a test lets them go, by text.
const holds = new Map();

/**
 * A turn of `input` is `steps` steps, each producing one word. A session
 * keeps them as records `{ turnId, step, word }`, with the turn's start and
 * end marked, and a yield as its own record.
 */
function scriptedHarness({ steps = 3 } = {}) {
  return () => ({
    async open({ store }) {
      opened.count += 1;
      if (openHold.until) await openHold.until;
      const loaded = await store.load();
      const records = loaded.journal.map((record) => JSON.parse(decoder.decode(record.data)));
      let handedOff = false;
      let key = 0;
      const landing = new Set();
      const append = async (record, marks) => {
        if (handedOff) throw new Error("handed off");
        await store.append({ idempotencyKey: `scripted:${Date.now()}:${key++}`, data: encoder.encode(JSON.stringify(record)), marks });
        records.push(record);
      };
      const turnOf = (turnId) => records.filter((record) => record.turnId === turnId && record.word !== undefined);
      const openTurn = () => {
        for (let index = records.length - 1; index >= 0; index -= 1) {
          if (records[index].end) return null;
          if (records[index].start) return { id: records[index].turnId, input: records[index].input };
        }
        return null;
      };
      const run = (turnId, input, yieldAt) => {
        const asked = { yield: false };
        return scriptedTurn(async (push, signal) => {
          try {
            return await steps_(turnId, input, yieldAt, push, signal, asked);
          } catch (error) {
            // A cancel ends the turn; a handoff, or an engine that stopped,
            // stores nothing more.
            if (signal.aborted && !handedOff && error?.code !== "FX_HARNESS_STOPPED") await append({ turnId, end: true }, [{ end: true }]).catch(() => {});
            throw error;
          }
        }, () => { handedOff = true; }, () => { asked.yield = true; });
      };
      const steps_ = async (turnId, input, yieldAt, push, signal, asked) => {
        if (input === crashing) {
          const starts = (crashStarts.get(turnId) ?? 0) + 1;
          crashStarts.set(turnId, starts);
          if (starts <= 2) throw harnessStopped("the engine exited mid-turn");
          await append({ turnId, end: true }, [{ end: true }]);
          throw Object.assign(new Error("This turn crashed fx three times, so fx stopped it. Send a message to go on."), { code: "crash_loop" });
        }
        if (input === stall && stallsOnce.delete(input)) throw harnessStopped("the engine exited mid-turn");
        if (input === brittle || input === shattered) {
          // The engine dies at its next model request, which a cancel that
          // arrives first avoids, as fx's kernel does.
          await sleep(5);
          if (input === brittle && signal.aborted) throw new Error("aborted");
          throw harnessStopped("the engine exited mid-turn");
        }
        if (input === faulting) {
          await append({ turnId, end: true }, [{ end: true }]);
          return { stopReason: "error", error: { name: "Error", message: faultMessage } };
        }
        let first = true;
        for (let step = turnOf(turnId).length; step < steps; step += 1) {
          if (!first && (asked.yield || (yieldAt !== undefined && Date.now() >= yieldAt))) {
            await append({ turnId, yield: true }, [{ yield: true }]);
            const yieldHold = holds.get(`${input}-yield`);
            if (yieldHold) {
              yieldHold.started();
              await yieldHold.released;
            }
            return { stopReason: "yielded" };
          }
          first = false;
          const word = `${input}-${step}`;
          const hold = holds.get(word);
          if (hold) {
            hold.started();
            await Promise.race([hold.released, new Promise((_resolve, reject) => signal.addEventListener("abort", () => reject(new Error("aborted")), { once: true }))]);
          }
          // A step takes time, as a model call or a tool does.
          await sleep(2);
          if (signal.aborted) throw new Error("aborted");
          ran.push(`${turnId}:${step}`);
          const last = step === steps - 1;
          if (last && endsLate.delete(input)) {
            // The end record is still on its way when the engine stops.
            const write = sleep(150).then(() => append({ turnId, step, word, end: true }, [{ end: true }]));
            landing.add(write);
            push({ type: "text_delta", delta: `${word} ` });
            throw harnessStopped("the engine exited as the turn ended");
          }
          await append({ turnId, step, word, ...(last ? { end: true } : {}) }, last ? [{ end: true }] : []);
          push({ type: "text_delta", delta: `${word} ` });
        }
        if (stopsAfterEnd.delete(input)) throw harnessStopped("the engine exited after the turn ended");
        return { stopReason: "end_turn" };
      };
      return {
        prompt(input, { turnId, yieldAt } = {}) {
          prompted.push(turnId);
          // A harness refuses an input with a turn that ends in an error
          // before it writes anything, as fx's kernel refuses an empty
          // prompt. One that throws cannot run a turn at all.
          if (flaky.delete(input)) throw new Error("the harness stopped");
          if (stopping.delete(input) || input === doomed) {
            const stopped = harnessStopped("the engine exited");
            const result = Promise.reject(stopped);
            result.catch(() => {});
            return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() { throw stopped; } };
          }
          if (input === "refuse") return scriptedTurn(async () => ({ stopReason: "error", error: { name: "Error", message: "refused" } }), () => {});
          const started = append({ turnId, start: true, input }, [{ start: turnId }]);
          return chain(started, () => run(turnId, input, yieldAt));
        },
        resume({ yieldAt, afterCutoff, rerun, cancelled } = {}) {
          resumes.count += 1;
          const open = openTurn();
          resumes.calls.push({ turnId: open.id, afterCutoff: afterCutoff === true, cancelled: cancelled === true });
          // A resume of a turn its host cancelled ends it with no step, as
          // fx's engine does (`fx-harness.js` resume).
          if (cancelled === true) {
            return scriptedTurn(async () => {
              await append({ turnId: open.id, end: true }, [{ end: true }]);
              return { stopReason: "cancelled" };
            }, () => {});
          }
          if (open.input === cutting && afterCutoff !== true) crashedResumes.set(open.id, (crashedResumes.get(open.id) ?? 0) + 1);
          if ((crashedResumes.get(open.id) ?? 0) >= 3) return crashLoopTurn(open.id, append);
          // Cut off three times in a row, the turn's step is not run again: it ends cancelled.
          if (open.input === cutting && rerun === false) {
            return scriptedTurn(async () => {
              await append({ turnId: open.id, end: true }, [{ end: true }]);
              return { stopReason: "cancelled" };
            }, () => {});
          }
          return run(open.id, open.input, yieldAt);
        },
        get openTurn() {
          const open = openTurn();
          return open && { id: open.id };
        },
        settled: async () => {
          if (settledDelay.ms > 0) await sleep(settledDelay.ms);
        },
        saveCheckpoint: async () => {},
        exportCheckpoint: async () => encoder.encode(JSON.stringify(records.filter((record) => record.word !== undefined).map((record) => record.word))),
        // Closing waits for the records still landing, as fx's engine does,
        // and takes `closeDelay.ms` more, as an engine that saves on close.
        close: async () => {
          await Promise.allSettled([...landing]);
          if (closeDelay.ms > 0) await sleep(closeDelay.ms);
          closed.count += 1;
        },
      };
    },
  });
}

// A turn that ends with the crash-loop guard's error, as the engine answers it.
function crashLoopTurn(turnId, append) {
  return scriptedTurn(async () => {
    await append({ turnId, end: true }, [{ end: true }]);
    throw Object.assign(new Error("This turn crashed fx three times, so fx stopped it. Send a message to go on."), { code: "crash_loop" });
  }, () => {});
}

// A turn: its events as an async iterable, its `result`, and `cancel()`; a
// handoff stops it and stores nothing more.
function scriptedTurn(body, onHandoff, onYield = () => {}) {
  const queue = [];
  let wake = null;
  let finished = false;
  const controller = new AbortController();
  let cancelled = false;
  const result = body((event) => { queue.push(event); wake?.(); }, controller.signal)
    .catch((error) => {
      // A stopped harness is not a turn's outcome; it reaches the core as is.
      if (error?.code === "FX_HARNESS_STOPPED" || error?.code === "crash_loop") throw error;
      return cancelled ? { stopReason: "cancelled" } : { stopReason: "error", error: { name: "Error", message: String(error?.message ?? error) } };
    })
    .finally(() => { finished = true; wake?.(); });
  void result.catch(() => {});
  return {
    result,
    steer: async () => {},
    yield: async () => { onYield(); },
    cancel(options = {}) {
      if (options.reason === "handoff") onHandoff();
      cancelled = true;
      controller.abort();
    },
    async *[Symbol.asyncIterator]() {
      for (;;) {
        while (queue.length) yield queue.shift();
        if (finished) return;
        await new Promise((resolve) => { wake = resolve; });
        wake = null;
      }
    },
  };
}

// A turn that starts once `before` resolves.
function chain(before, next) {
  let turn = null;
  const ready = before.then(() => { turn = next(); return turn; });
  // A turn whose start was refused rejects; the core may never ask.
  const result = ready.then((value) => value.result);
  void result.catch(() => {});
  return {
    result,
    steer: async (...args) => (await ready).steer(...args),
    yield: () => ready.then((value) => value.yield?.(), () => {}),
    // A turn whose start was refused has nothing to cancel.
    cancel: (options) => { ready.then((value) => value.cancel(options), () => {}); },
    async *[Symbol.asyncIterator]() { yield* await ready; },
  };
}

const createAgent = createDurableAgentFactory({ harness: scriptedHarness(), defaultDurability: async () => memory(), name: "createScriptedAgent" });

// Agents that record which of them opened each session's engine, by `tag`.
const openedBy = [];
const createTaggedAgent = createDurableAgentFactory({
  harness: ({ tag }) => {
    const plugged = scriptedHarness()();
    return { open: (args) => { openedBy.push([tag, args.sessionId]); return plugged.open(args); } };
  },
  defaultDurability: async () => memory(),
  name: "createTaggedAgent",
});
const openersOf = (sessionId) => [...new Set(openedBy.filter(([, id]) => id === sessionId).map(([tag]) => tag))];

async function durabilityFor(options = {}) {
  if (durabilityKind === "memory") return memory(options);
  const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
  dirs.push(dir);
  return durabilityAt(dir, options);
}

// A durability of this run's kind on `dir`: each call is another server on
// the same store.
async function durabilityAt(dir, options = {}) {
  // A queue-held lease needs a deadline: a function's, ten minutes away.
  if (durabilityKind === "queue") return (await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000, ...options })).durability;
  return durabilityKind === "world" ? appWorldAt(dir, options) : local({ dir, ...options });
}

async function textOf(turn) {
  let text = "";
  for await (const event of turn) if (event.type === "text_delta") text += event.delta;
  return { text: text.trim(), result: await turn.result };
}

// Reads `count` lines, or fewer when `until(lines)` holds first or the stream
// stays quiet for `quietMs`. A read that runs while a turn does passes `until`
// and a long `quietMs`, so a slow start does not end it early.
async function readLines(stream, count, quietMs = 300, until = () => false) {
  const reader = stream.getReader();
  const streamDecoder = new TextDecoder();
  let buffered = "";
  const lines = [];
  while (lines.length < count && !until(lines)) {
    let timer;
    const quiet = new Promise((resolve) => { timer = setTimeout(() => resolve({ done: true }), quietMs); });
    const { value, done } = await Promise.race([reader.read(), quiet]);
    clearTimeout(timer);
    if (done) break;
    buffered += streamDecoder.decode(value, { stream: true });
    for (let index = buffered.indexOf("\n"); index >= 0; index = buffered.indexOf("\n")) {
      lines.push(JSON.parse(buffered.slice(0, index)));
      buffered = buffered.slice(index + 1);
    }
  }
  await reader.cancel();
  return lines;
}

const tests = [];
const test = (name, fn) => tests.push([name, fn]);

test("a prompt runs its steps, and the session replays from any cursor", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const { text, result } = await textOf(session.prompt("alpha", { messageId: "turn-a" }));
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "alpha-0 alpha-1 alpha-2");
  const lines = await readLines(session.stream(0), 8);
  assert.deepEqual(lines.map((line) => line.type), ["turn_start", "text_delta", "text_delta", "text_delta", "turn_end"]);
  const later = await readLines(session.stream(lines[2].cursor), 8);
  assert.deepEqual(later, lines.slice(3), "a reconnect from a cursor shows the lines after it");
  assert.deepEqual(JSON.parse(decoder.decode(await session.checkpoint())), ["alpha-0", "alpha-1", "alpha-2"]);
  await agent.close();
});

test("a turn longer than the time limit continues in the next delivery, each step once", async () => {
  const agent = createAgent({ durability: await durabilityFor({ maxDurationMs: 1, reserveMs: 0 }) });
  const session = agent.session();
  const before = ran.length;
  const { text, result } = await textOf(session.prompt("beta", { messageId: "turn-b" }));
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "beta-0 beta-1 beta-2");
  assert.deepEqual(ran.slice(before), ["turn-b:0", "turn-b:1", "turn-b:2"]);
  const lines = await readLines(session.stream(0), 16);
  assert.equal(lines.filter((line) => line.type === "turn_yield").length, 2);
  assert.equal(lines.filter((line) => line.type === "turn_resume").length, 2);
  await agent.close();
});

test("a duration must be one a timer can wait", async () => {
  // setTimeout and setInterval run a longer delay at once: each step would be
  // cut off as it starts, and a worker would poll or renew without pause.
  const longest = 2 ** 31 - 1;
  assert.throws(() => memory({ maxDurationMs: longest + 1 }), { name: "TypeError", message: `memory() maxDurationMs must be at most ${longest}` });
  for (const key of ["maxDurationMs", "pollMs", "leaseMs"]) {
    assert.throws(() => world(() => ({}), { [key]: longest + 1 }), { name: "TypeError", message: `world() ${key} must be at most ${longest}` }, key);
    assert.doesNotThrow(() => world(() => ({}), { [key]: longest }), key);
  }
  const deadlines = [];
  const agent = createAgent({ durability: await durabilityFor({ maxDurationMs: longest }), onEvent: (event) => { if (event.type === "session.deadline") deadlines.push(event); } });
  const { text, result } = await textOf(agent.session().prompt("zenith", { messageId: "turn-zenith" }));
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "zenith-0 zenith-1 zenith-2");
  assert.deepEqual(deadlines, [], "the longest time limit cuts no step off");
  await agent.close();
});

if (durabilityKind === "world" || durabilityKind === "queue") {
  test("a World deadline further off than a timer can wait cuts no step off", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(dir);
    const durability = await durabilityAt(dir);
    const thirtyDaysMs = 30 * 24 * 60 * 60 * 1000;
    durability.world().getRuntimeDeadline = async () => new Date(Date.now() + thirtyDaysMs);
    const deadlines = [];
    const agent = createAgent({ durability, onEvent: (event) => { if (event.type === "session.deadline") deadlines.push(event); } });
    const { text, result } = await textOf(agent.session().prompt("nadir", { messageId: "turn-nadir" }));
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "nadir-0 nadir-1 nadir-2");
    assert.deepEqual(deadlines, [], "a deadline 30 days off cuts no step off");
    await agent.close();
  });

  function makeDeadlineHarness(worldInstance) {
    const als = new AsyncLocalStorage();
    const origCreate = worldInstance.createQueueHandler.bind(worldInstance);
    worldInstance.createQueueHandler = (prefix, fn) => origCreate(prefix, (message, meta) => als.run(message?.input?.messageId, () => fn(message, meta)));
    let wave = null;
    worldInstance.getRuntimeDeadline = () => {
      const id = als.getStore();
      if (!wave || !wave.specs.has(id)) return Promise.resolve(undefined);
      const current = wave;
      const round = current.calls.get(id) ?? 0;
      current.calls.set(id, round + 1);
      let pending = current.rounds.get(round);
      if (!pending) {
        pending = new Map();
        current.rounds.set(round, pending);
      }
      return new Promise((resolve, reject) => {
        pending.set(id, { resolve, reject });
        if (pending.size === current.specs.size) {
          for (const target of current.order) {
            const waiter = pending.get(target);
            const spec = current.specs.get(target);
            if (!waiter || !spec) continue;
            if (spec.error) waiter.reject(spec.error);
            else waiter.resolve(spec.value);
          }
        }
      });
    };
    return {
      setWave(specs, order) {
        wave = { specs, order, calls: new Map(), rounds: new Map() };
      },
      clearWave() {
        wave = null;
      },
      prompt(agent, messageId) {
        return als.run(messageId, () => agent.session().prompt("ping", { messageId }));
      },
    };
  }

  function createYieldAgent(recorded, options) {
    return createDurableAgentFactory({
      harness: () => {
        const inner = scriptedHarness({ steps: 1 })();
        return {
          async open(args) {
            const session = await inner.open(args);
            return {
              ...session,
              prompt(input, promptOptions = {}) {
                recorded.set(promptOptions.turnId, promptOptions.yieldAt);
                return session.prompt(input, promptOptions);
              },
              get openTurn() { return session.openTurn; },
            };
          },
        };
      },
      defaultDurability: async () => memory(),
      name: "createYieldAgent",
    })(options);
  }

  test("per-request runtime deadline stays isolated across concurrent deliveries", async () => {
    const reserveMs = 1_000;
    const runCases = async (durability, label) => {
      const worldInstance = durability.world();
      const dh = makeDeadlineHarness(worldInstance);
      const recorded = new Map();
      const agent = createYieldAgent(recorded, { durability });
      try {
        await textOf(dh.prompt(agent, `${label}-warmup`));
        const checkWave = async (tag, offsets, orderIdx) => {
          const base = Date.now();
          const ids = offsets.map((_, i) => `${label}-${tag}-${i}`);
          const specs = new Map(offsets.map((offset, i) => [ids[i], { value: new Date(base + offset) }]));
          const order = orderIdx.map((i) => ids[i]);
          dh.setWave(specs, order);
          await Promise.all(ids.map((id) => textOf(dh.prompt(agent, id))));
          for (let i = 0; i < ids.length; i += 1) {
            const expected = base + offsets[i] - reserveMs;
            assert.equal(recorded.get(ids[i]), expected, `${label} ${tag} ${ids[i]} expected yieldAt ${expected}, got ${recorded.get(ids[i])}`);
          }
        };
        await checkWave("fwd", [60_000, 10_000], [0, 1]);
        await checkWave("rev", [60_000, 10_000], [1, 0]);
        for (let seed = 1; seed <= 20; seed += 1) {
          let s = seed >>> 0;
          const next = () => {
            s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
            return s / 0x100000000;
          };
          const offsets = [15_000, 45_000, 75_000, 105_000];
          const orderIdx = [0, 1, 2, 3];
          for (let i = orderIdx.length - 1; i > 0; i -= 1) {
            const j = Math.floor(next() * (i + 1));
            [orderIdx[i], orderIdx[j]] = [orderIdx[j], orderIdx[i]];
          }
          await checkWave(`seed${seed}`, offsets, orderIdx);
        }
      } finally {
        dh.clearWave();
        await agent.close();
      }
    };
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(dir);
    await runCases(await durabilityAt(dir, { reserveMs }), durabilityKind);
    const inlineDir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(inlineDir);
    const { durability: inlineDurability } = await queueWorldAt(inlineDir, { queueLeases: true, runInRequest: true, maxDurationMs: 600_000, reserveMs });
    await runCases(inlineDurability, "inline");
  });

  test("per-request runtime deadline ignores Invalid Date without TimeoutNaNWarning", async () => {
    const reserveMs = 1_000;
    const warnings = [];
    const onWarning = (warning) => { warnings.push(warning); };
    process.on("warning", onWarning);
    try {
      const dir1 = await mkdtemp(join(tmpdir(), "libfx-core-"));
      dirs.push(dir1);
      const maxDurationMs = 120_000;
      const d1 = await durabilityAt(dir1, { reserveMs, maxDurationMs });
      d1.world().getRuntimeDeadline = async () => new Date("not-a-date");
      const r1 = new Map();
      const a1 = createYieldAgent(r1, { durability: d1 });
      const before = Date.now();
      try {
        await textOf(a1.session().prompt("ping", { messageId: "inv-fallback" }));
      } finally {
        await a1.close();
      }
      const after = Date.now();
      const y1 = r1.get("inv-fallback");
      assert.equal(typeof y1, "number");
      assert.ok(Number.isFinite(y1), `expected finite yieldAt, got ${y1}`);
      assert.ok(y1 >= before + maxDurationMs - reserveMs && y1 <= after + maxDurationMs - reserveMs, `expected fallback near maxDurationMs, got ${y1}`);

      if (durabilityKind === "world") {
        const dir2 = await mkdtemp(join(tmpdir(), "libfx-core-"));
        dirs.push(dir2);
        const d2 = await durabilityAt(dir2, { reserveMs });
        d2.world().getRuntimeDeadline = async () => new Date(NaN);
        const r2 = new Map();
        const a2 = createYieldAgent(r2, { durability: d2 });
        try {
          await textOf(a2.session().prompt("ping", { messageId: "inv-null" }));
        } finally {
          await a2.close();
        }
        assert.equal(r2.get("inv-null"), undefined, "Invalid Date with no maxDurationMs leaves yieldAt undefined");
      }
      assert.deepEqual(warnings.filter((w) => w.name === "TimeoutNaNWarning"), [], "no TimeoutNaNWarning emitted");
    } finally {
      process.off("warning", onWarning);
    }
  });

  test("per-request runtime deadline rejection does not wipe a concurrent delivery's deadline", async () => {
    const reserveMs = 1_000;
    const maxDurationMs = 180_000;
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(dir);
    const durability = await durabilityAt(dir, { reserveMs, maxDurationMs });
    const dh = makeDeadlineHarness(durability.world());
    const recorded = new Map();
    const agent = createYieldAgent(recorded, { durability });
    try {
      await textOf(dh.prompt(agent, "rej-warmup"));
      const base = Date.now();
      const goodDeadline = base + 60_000;
      dh.setWave(
        new Map([
          ["rej-good", { value: new Date(goodDeadline) }],
          ["rej-bad", { error: new Error("deadline boom") }],
        ]),
        ["rej-good", "rej-bad"],
      );
      const before = Date.now();
      await Promise.all([textOf(dh.prompt(agent, "rej-good")), textOf(dh.prompt(agent, "rej-bad"))]);
      const after = Date.now();
      assert.equal(recorded.get("rej-good"), goodDeadline - reserveMs, "valid concurrent deadline was not wiped");
      const badYield = recorded.get("rej-bad");
      assert.ok(Number.isFinite(badYield), `expected finite fallback yieldAt, got ${badYield}`);
      assert.ok(badYield >= before + maxDurationMs - reserveMs && badYield <= after + maxDurationMs - reserveMs, `expected fallback near maxDurationMs, got ${badYield}`);
    } finally {
      dh.clearWave();
      await agent.close();
    }
  });
}

test("a step cut off at the deadline continues in the next delivery", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  let started;
  const hold = { started: () => started(), released: new Promise(() => {}) };
  const holding = new Promise((resolve) => { started = resolve; });
  holds.set("gamma-1", hold);
  const before = ran.length;
  const turn = session.prompt("gamma", { messageId: "turn-g" });
  await holding;
  holds.delete("gamma-1");
  agent[Symbol.for("libfx.durableInternals")].stopAtDeadline(session.id);
  const { text, result } = await textOf(turn);
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "gamma-0 gamma-1 gamma-2");
  assert.deepEqual(ran.slice(before), ["turn-g:0", "turn-g:1", "turn-g:2"], "the cut-off step ran once, in the next delivery");
  await agent.close();
});

test("a deadline that fires after a cancelled turn's end record lands still writes turn_end", async () => {
  const durability = await durabilityFor();
  let agent;
  let sessionId;
  let fired = false;
  let markStarted;
  const started = new Promise((resolve) => { markStarted = resolve; });
  const harness = {
    async open({ sessionId: id, store }) {
      sessionId = id;
      let seq = 0;
      const append = (marks) => store.append({ idempotencyKey: `late-cancel:${seq++}`, data: encoder.encode("{}"), marks });
      const turn = (turnId) => {
        let cancelFn;
        let finished = false;
        const result = (async () => {
          await append([{ start: turnId }]);
          markStarted();
          await new Promise((resolve) => { cancelFn = resolve; });
          await append([{ end: true }]);
          if (!fired) {
            fired = true;
            agent[Symbol.for("libfx.durableInternals")].stopAtDeadline(sessionId);
          }
          finished = true;
          return { stopReason: "cancelled", usage: {} };
        })();
        return {
          result,
          cancel() { if (!finished) cancelFn?.(); },
          async *[Symbol.asyncIterator]() { await result; },
        };
      };
      return {
        openTurn: null,
        prompt: (_input, options) => turn(options.turnId),
        resume: () => turn("turn-cancel-deadline"),
        settled: () => Promise.resolve(),
        saveCheckpoint: () => Promise.resolve(),
        close: () => Promise.resolve(),
      };
    },
  };
  const createLateCancelAgent = createDurableAgentFactory({
    harness: () => harness,
    defaultDurability: async () => memory(),
    name: "createLateCancelAgent",
  });
  agent = createLateCancelAgent({ durability });
  const session = agent.session();
  const turn = session.prompt("cancel-then-deadline", { messageId: "turn-cancel-deadline" });
  await started;
  await session.cancel();
  let timer;
  const outcome = await Promise.race([
    textOf(turn),
    new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("timed out waiting for turn_end after late deadline on cancelled turn")), 5000); }),
  ]);
  clearTimeout(timer);
  assert.equal(fired, true, "the deadline fired right after the cancelled turn's end record landed");
  assert.equal(outcome.result.stopReason, "cancelled");
  await agent.close();
});

// local() keeps each World's queue in its process, so a message that comes back
// stays with the agent that handed off; a resume continues the turn there (next test).
if (durabilityKind !== "local") {
  test("a hand-off stops a turn at its next step, and another agent continues it, each step once", async () => {
    const durability = await durabilityFor();
    const events = [];
    const onEvent = (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); };
    const first = createAgent({ durability, onEvent });
    const second = createAgent({ durability, onEvent });
    const session = first.session();
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("kappa-1", { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    const before = ran.length;
    // An agent joins its process's queue once used. Both take deliveries,
    // the first one first.
    await first.newSessionId();
    await second.newSessionId();
    const turn = session.prompt("kappa", { messageId: "turn-k" });
    await holding;
    const handedOff = first.handOff();
    release();
    await handedOff;
    holds.delete("kappa-1");
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "kappa-0 kappa-1 kappa-2");
    assert.deepEqual(ran.slice(before), ["turn-k:0", "turn-k:1", "turn-k:2"], "each step ran once");
    const lines = await readLines(session.stream(0), 16);
    assert.equal(lines.filter((line) => line.type === "turn_yield").length, 1);
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const releases = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release");
    assert.ok(releases.length > 0);
    assert.ok(releases.every((entry) => entry.cutoff === undefined), "a yield is not a cut-off");
    assert.deepEqual(events, [], "nothing was cut off");
    await first.close();
    await second.close();
  });

  test("a hand-off bound that expires while a yielded turn closes its harness does not mark it cut off", async () => {
    const durability = await durabilityFor();
    const events = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); } });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("kappa-teardown-1", { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    let yieldReady;
    let releaseYield;
    const yielding = new Promise((resolve) => { yieldReady = resolve; });
    holds.set("kappa-teardown-yield", { started: () => yieldReady(), released: new Promise((resolve) => { releaseYield = resolve; }) });
    const before = ran.length;
    await first.newSessionId();
    await second.newSessionId();
    const turn = session.prompt("kappa-teardown", { messageId: "turn-kt" });
    await holding;
    const handedOff = first.handOff();
    release();
    await yielding;
    closeDelay.ms = 120;
    try {
      const bounded = first.handOff({ within: 30 });
      releaseYield();
      await Promise.all([handedOff, bounded]);
    } finally {
      closeDelay.ms = 0;
    }
    holds.delete("kappa-teardown-1");
    holds.delete("kappa-teardown-yield");
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "kappa-teardown-0 kappa-teardown-1 kappa-teardown-2");
    assert.deepEqual(ran.slice(before), ["turn-kt:0", "turn-kt:1", "turn-kt:2"], "each step ran once");
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const releases = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release");
    assert.ok(releases.length > 0);
    assert.ok(releases.every((entry) => entry.cutoff === undefined), "a clean yield whose teardown outlasts within is not a cut-off");
    assert.deepEqual(events, [], "no hand-off cut-off fires after a clean yield");
    await first.close();
    await second.close();
  });

  test("a hand-off bound that expires during harness.settled() or ui.settle() after a clean yield emits no session.handoff", async () => {
    const durability = await durabilityFor();
    const events = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); } });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("kappa-settle-1", { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    let yieldReady;
    let releaseYield;
    const yielding = new Promise((resolve) => { yieldReady = resolve; });
    holds.set("kappa-settle-yield", { started: () => yieldReady(), released: new Promise((resolve) => { releaseYield = resolve; }) });
    const before = ran.length;
    await first.newSessionId();
    await second.newSessionId();
    const turn = session.prompt("kappa-settle", { messageId: "turn-ks" });
    await holding;
    const handedOff = first.handOff();
    release();
    await yielding;
    const slow = slowChunkWrites((text) => (text.includes('"type":"turn_yield"') ? 80 : 0));
    settledDelay.ms = 80;
    try {
      const bounded = first.handOff({ within: 30 });
      releaseYield();
      await Promise.all([handedOff, bounded]);
    } finally {
      settledDelay.ms = 0;
      slow.restore();
    }
    holds.delete("kappa-settle-1");
    holds.delete("kappa-settle-yield");
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "kappa-settle-0 kappa-settle-1 kappa-settle-2");
    assert.deepEqual(ran.slice(before), ["turn-ks:0", "turn-ks:1", "turn-ks:2"], "each step ran once");
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const releases = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release");
    assert.ok(releases.length > 0);
    assert.ok(releases.every((entry) => entry.cutoff === undefined), "a clean yield whose settle outlasts within is not a cut-off");
    assert.deepEqual(events, [], "no hand-off event fires while settling a yielded turn");
    await first.close();
    await second.close();
  });

  test("a hand-off cuts off a step that outlasts its bound, as the deadline does, and the next delivery runs it once", async () => {
    const durability = await durabilityFor();
    const events = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); } });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("lambda-1", { started: () => started(), released: new Promise(() => {}) });
    const before = ran.length;
    // An agent joins its process's queue once used. Both take deliveries,
    // the first one first.
    await first.newSessionId();
    await second.newSessionId();
    const turn = session.prompt("lambda", { messageId: "turn-l" });
    await holding;
    holds.delete("lambda-1");
    await first.handOff({ within: 20 });
    assert.deepEqual(events, ["session.handoff"]);
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "lambda-0 lambda-1 lambda-2");
    assert.deepEqual(ran.slice(before), ["turn-l:0", "turn-l:1", "turn-l:2"], "the cut-off step ran once, in the next delivery");
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const cutoffs = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release" && entry.cutoff !== undefined);
    assert.deepEqual(cutoffs.map((entry) => entry.cutoff), ["turn-l"], "the bound's release names the turn it cut off");
    await first.close();
    await second.close();
  });

  test("a later hand-off's bound cuts off a step that an earlier hand-off without one left running", async () => {
    const durability = await durabilityFor();
    const events = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); } });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("phi2-1", { started: () => started(), released: new Promise(() => {}) });
    const before = ran.length;
    // An agent joins its process's queue once used. Both take deliveries,
    // the first one first.
    await first.newSessionId();
    await second.newSessionId();
    const turn = session.prompt("phi2", { messageId: "turn-phi2" });
    await holding;
    holds.delete("phi2-1");
    // Without a bound, the first hand-off waits on a step that never returns;
    // the second one's bound cuts it off, as SIGTERM's does after a deploy's,
    // and a third, longer bound leaves that cut-off where it is.
    const unbounded = first.handOff();
    const bounded = first.handOff({ within: 20 });
    const longer = first.handOff({ within: 600_000 });
    await Promise.all([unbounded, bounded, longer]);
    assert.deepEqual(events, ["session.handoff"]);
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "phi2-0 phi2-1 phi2-2");
    assert.deepEqual(ran.slice(before), ["turn-phi2:0", "turn-phi2:1", "turn-phi2:2"], "the cut-off step ran once, in the next delivery");
    await first.close();
    await second.close();
  });
}

if (durabilityKind === "local") {
  test("on local(), a hand-off's turn continues at the next resume, each step once", async () => {
    const durability = await durabilityFor();
    const first = createAgent({ durability });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("nu-1", { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    const before = ran.length;
    const turn = session.prompt("nu", { messageId: "turn-n" });
    await holding;
    const handedOff = first.handOff();
    release();
    await handedOff;
    holds.delete("nu-1");
    void second.session(session.id).resume().result.catch(() => {});
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "nu-0 nu-1 nu-2");
    assert.deepEqual(ran.slice(before), ["turn-n:0", "turn-n:1", "turn-n:2"], "each step ran once");
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const releases = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release");
    assert.ok(releases.every((entry) => entry.cutoff === undefined), "a yield is not a cut-off");
    await first.close();
    await second.close();
  });

  test("a hand-off bound that expires while a yielded turn closes its harness does not mark it cut off", async () => {
    const durability = await durabilityFor();
    const events = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); } });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("nu-teardown-1", { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    let yieldReady;
    let releaseYield;
    const yielding = new Promise((resolve) => { yieldReady = resolve; });
    holds.set("nu-teardown-yield", { started: () => yieldReady(), released: new Promise((resolve) => { releaseYield = resolve; }) });
    const before = ran.length;
    const turn = session.prompt("nu-teardown", { messageId: "turn-nt" });
    await holding;
    const handedOff = first.handOff();
    release();
    await yielding;
    closeDelay.ms = 120;
    try {
      const bounded = first.handOff({ within: 30 });
      releaseYield();
      await Promise.all([handedOff, bounded]);
    } finally {
      closeDelay.ms = 0;
    }
    holds.delete("nu-teardown-1");
    holds.delete("nu-teardown-yield");
    void second.session(session.id).resume().result.catch(() => {});
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "nu-teardown-0 nu-teardown-1 nu-teardown-2");
    assert.deepEqual(ran.slice(before), ["turn-nt:0", "turn-nt:1", "turn-nt:2"], "each step ran once");
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const releases = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release");
    assert.ok(releases.length > 0);
    assert.ok(releases.every((entry) => entry.cutoff === undefined), "a clean yield whose teardown outlasts within is not a cut-off");
    assert.deepEqual(events, [], "no hand-off cut-off fires after a clean yield");
    await first.close();
    await second.close();
  });

  test("a hand-off bound that expires during harness.settled() or ui.settle() after a clean yield emits no session.handoff", async () => {
    const durability = await durabilityFor();
    const events = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.handoff" || event.type === "session.deadline") events.push(event.type); } });
    const second = createAgent({ durability });
    const session = first.session();
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    holds.set("nu-settle-1", { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    let yieldReady;
    let releaseYield;
    const yielding = new Promise((resolve) => { yieldReady = resolve; });
    holds.set("nu-settle-yield", { started: () => yieldReady(), released: new Promise((resolve) => { releaseYield = resolve; }) });
    const before = ran.length;
    const turn = session.prompt("nu-settle", { messageId: "turn-ns" });
    await holding;
    const handedOff = first.handOff();
    release();
    await yielding;
    const slow = slowChunkWrites((text) => (text.includes('"type":"turn_yield"') ? 80 : 0));
    settledDelay.ms = 80;
    try {
      const bounded = first.handOff({ within: 30 });
      releaseYield();
      await Promise.all([handedOff, bounded]);
    } finally {
      settledDelay.ms = 0;
      slow.restore();
    }
    holds.delete("nu-settle-1");
    holds.delete("nu-settle-yield");
    void second.session(session.id).resume().result.catch(() => {});
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "nu-settle-0 nu-settle-1 nu-settle-2");
    assert.deepEqual(ran.slice(before), ["turn-ns:0", "turn-ns:1", "turn-ns:2"], "each step ran once");
    const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const releases = (await log.read()).map(({ entry }) => entry).filter((entry) => entry?.k === "release");
    assert.ok(releases.length > 0);
    assert.ok(releases.every((entry) => entry.cutoff === undefined), "a clean yield whose settle outlasts within is not a cut-off");
    assert.deepEqual(events, [], "no hand-off event fires while settling a yielded turn");
    await first.close();
    await second.close();
  });
}

test("an agent that took a hand-off sends each delivery back to the queue unread", async () => {
  const durability = await durabilityFor();
  const agent = createAgent({ durability });
  // A delivery names its session by id, so the id is minted first.
  const sessionId = await agent.newSessionId();
  // With nothing running, the hand-off ends at once.
  await agent.handOff();
  const opens = opened.count;
  const result = await agent[Symbol.for("libfx.durableInternals")].deliver(
    { type: "prompt", sessionId, messageId: "turn-m", agent: agent.name },
    { messageId: "delivery-m", attempt: 0 },
  );
  assert.deepEqual(result, { timeoutSeconds: 2 }, "the queue delivers it again later, to another process");
  assert.equal(opened.count, opens, "no engine opened");
  await agent.close();
});

test("a hand-off's bound must be a number of milliseconds a timer can wait", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  await assert.rejects(agent.handOff({ within: -1 }), TypeError);
  await assert.rejects(agent.handOff({ within: "5" }), TypeError);
  // setTimeout runs a longer delay at once, which would cut every turn off.
  await assert.rejects(agent.handOff({ within: 2 ** 31 }), TypeError);
  await agent.handOff({ within: 2 ** 31 - 1 });
  await agent.close();
});

test("two agents prompting one session run its turns one at a time, in one history", async () => {
  const durability = await durabilityFor();
  const first = createAgent({ durability });
  const second = createAgent({ durability });
  const session = first.session();
  await textOf(session.prompt("delta", { messageId: "turn-d" }));
  const [a, b] = await Promise.all([
    textOf(first.session(session.id).prompt("one", { messageId: "turn-1" })),
    textOf(second.session(session.id).prompt("two", { messageId: "turn-2" })),
  ]);
  assert.equal(a.text, "one-0 one-1 one-2");
  assert.equal(b.text, "two-0 two-1 two-2");
  const words = JSON.parse(decoder.decode(await first.session(session.id).checkpoint()));
  assert.equal(words.length, 9);
  for (const name of ["one", "two"]) {
    const at = words.indexOf(`${name}-0`);
    assert.deepEqual(words.slice(at, at + 3), [`${name}-0`, `${name}-1`, `${name}-2`], "turns never interleave");
  }
  await first.close();
  await second.close();
});

test("agents with different names each run only their own sessions' turns", async () => {
  const durability = await durabilityFor();
  // Each agent's own prompts reach it directly, never through the other.
  const forwarded = [];
  const onEvent = (event) => { if (event.type === "session.forwarded") forwarded.push(event); };
  const support = createTaggedAgent({ durability, name: "support", tag: "support", onEvent });
  const coding = createTaggedAgent({ durability, name: "coding", tag: "coding", onEvent });
  assert.equal(support.name, "support");
  const ours = support.session();
  const theirs = coding.session();
  for (let round = 0; round < 4; round += 1) {
    const [a, b] = await Promise.all([textOf(ours.prompt(`s${round}`)), textOf(theirs.prompt(`c${round}`))]);
    assert.equal(a.text, `s${round}-0 s${round}-1 s${round}-2`);
    assert.equal(b.text, `c${round}-0 c${round}-1 c${round}-2`);
  }
  assert.deepEqual(openersOf(ours.id), ["support"]);
  assert.deepEqual(openersOf(theirs.id), ["coding"]);
  assert.deepEqual(forwarded, [], "every delivery went to the agent its message names");
  await support.close();
  await coding.close();
});

test("a prompt to another agent's session runs on that session's agent", async () => {
  const durability = await durabilityFor();
  const events = [];
  const support = createTaggedAgent({ durability, name: "support", tag: "support" });
  const coding = createTaggedAgent({ durability, name: "coding", tag: "coding", onEvent: (event) => events.push(event) });
  const session = support.session();
  await textOf(session.prompt("first"));
  const { text, result } = await textOf(coding.session(session.id).prompt("second"));
  assert.equal(text, "second-0 second-1 second-2");
  assert.equal(result.stopReason, "end_turn");
  assert.deepEqual(openersOf(session.id), ["support"]);
  assert.ok(events.some((event) => event.type === "session.forwarded" && event.sessionId === session.id && event.agent === "support"), "the sender says it sent the message on");
  await support.close();
  await coding.close();
});

if (durabilityKind === "local") {
  // local() makes each agent a World of its own, which delivers only the
  // messages it queued, as world-local does.
  test("agents on one durability, each on a World of its own, still send each other's prompts on", async () => {
    const durability = await durabilityFor();
    const support = createTaggedAgent({ durability, name: "support", tag: "support" });
    const coding = createTaggedAgent({ durability, name: "coding", tag: "coding" });
    const ours = support.session();
    const theirs = coding.session();
    await Promise.all([textOf(ours.prompt("one")), textOf(theirs.prompt("two"))]);
    const [a, b] = await Promise.all([textOf(coding.session(ours.id).prompt("three")), textOf(support.session(theirs.id).prompt("four"))]);
    assert.equal(a.text, "three-0 three-1 three-2");
    assert.equal(b.text, "four-0 four-1 four-2");
    assert.deepEqual(openersOf(ours.id), ["support"]);
    assert.deepEqual(openersOf(theirs.id), ["coding"]);
    await support.close();
    await coding.close();
  });

  // `durability`, with each World's start run through `wrap(start, world)`.
  const wrappingWorldStart = (durability, wrap) => ({
    ...durability,
    async world() {
      const instance = await durability.world();
      const start = instance.start.bind(instance);
      instance.start = () => wrap(start, instance);
      return instance;
    },
  });

  // `durability`, with each World's start counted, and taking a while, so
  // starts that overlap show.
  const countingWorldStarts = (durability, starts) => wrappingWorldStart(durability, async (start) => {
    starts.count += 1;
    starts.running += 1;
    starts.most = Math.max(starts.most, starts.running);
    try {
      await sleep(20);
      return await start();
    } finally {
      starts.running -= 1;
    }
  });

  // world-local fails a start that reads its data folder's version file
  // while another start is writing it.
  test("agents that start their Worlds on one store at once start them one at a time", async () => {
    const starts = { count: 0, running: 0, most: 0 };
    const durability = countingWorldStarts(await durabilityFor(), starts);
    const names = ["support", "coding", "billing", "ops"];
    const agents = names.map((name) => createTaggedAgent({ durability, name, tag: name }));
    const results = await Promise.all(agents.map((agent, index) => textOf(agent.session().prompt(`w${index}`))));
    results.forEach(({ text }, index) => assert.equal(text, `w${index}-0 w${index}-1 w${index}-2`));
    assert.deepEqual([starts.count, starts.most], [names.length, 1], "each agent started its World, one at a time");
    for (const agent of agents) await agent.close();
  });

  test("Worlds on one folder named through a symlink start one at a time", async () => {
    const real = await mkdtemp(join(tmpdir(), "libfx-core-real-"));
    const link = `${real}-link`;
    await symlink(real, link);
    dirs.push(real, link);
    // The folder itself does not exist yet: the first start creates it.
    const starts = { count: 0, running: 0, most: 0 };
    const agents = [join(real, "sessions"), join(link, "sessions")].map((dir, index) => createTaggedAgent({
      durability: countingWorldStarts(local({ dir }), starts),
      name: `folder-${index}`,
      tag: `folder-${index}`,
    }));
    const results = await Promise.all(agents.map((agent, index) => textOf(agent.session().prompt(`f${index}`))));
    results.forEach(({ text }, index) => assert.equal(text, `f${index}-0 f${index}-1 f${index}-2`));
    assert.deepEqual([starts.count, starts.most], [2, 1], "the two Worlds of one folder started one at a time");
    for (const agent of agents) await agent.close();
  });

  // A World an app creates through world() may connect to a service at its
  // start, with no time limit.
  test("a World whose durability names no start turn starts while another start on its store hangs", async () => {
    // local()'s own Worlds start in turn; this one is local() without that.
    const { startTurnKey: _, ...durability } = await durabilityFor();
    const hung = [];
    const hanging = wrappingWorldStart(durability, (start, instance) => {
      if (hung.length > 0) return start();
      hung.push(instance);
      return new Promise(() => {});
    });
    const agents = ["support", "coding"].map((name) => createTaggedAgent({ durability: hanging, name, tag: name }));
    const ids = agents.map((agent) => agent.newSessionId());
    const first = await Promise.race([Promise.any(ids.map((id, index) => id.then(() => index))), sleep(3000).then(() => null)]);
    assert.notEqual(first, null, "an agent started its World within 3 s");
    const { text } = await textOf(agents[first].session().prompt("after"));
    assert.equal(text, "after-0 after-1 after-2");
    await agents[first].close();
    // The other agent's World never starts, so its close never ends.
    void agents[1 - first].close();
  });

  test("a World that fails to start leaves the next World on its store free to start", async () => {
    const failed = [];
    const durability = wrappingWorldStart(await durabilityFor(), async (start, instance) => {
      if (failed.length === 0) {
        failed.push(instance);
        throw new Error("the data folder is full");
      }
      return start();
    });
    const agents = ["support", "coding"].map((name) => createTaggedAgent({ durability, name, tag: name }));
    const results = await Promise.allSettled(agents.map((agent) => agent.newSessionId()));
    assert.deepEqual(results.map((result) => result.status).sort(), ["fulfilled", "rejected"]);
    assert.match(results.find((result) => result.status === "rejected").reason.message, /the data folder is full/);
    const started = agents[results.findIndex((result) => result.status === "fulfilled")];
    const { text } = await textOf(started.session().prompt("after"));
    assert.equal(text, "after-0 after-1 after-2");
    for (const agent of agents) await agent.close();
    // No agent holds the World that failed to start. Closing it is best
    // effort, as libfx's is: under Bun its HTTP agent cannot close.
    for (const instance of failed) await instance.close().catch(() => {});
  });
}

test("an agent's name defaults to default, and a malformed one is refused", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  assert.equal(agent.name, "default");
  await agent.close();
  for (const name of ["", "two words", "-dash", "x".repeat(65), 7, null]) {
    assert.throws(() => createAgent({ name }), /createScriptedAgent\(\) name must be 1 to 64 letters/, `refuses ${JSON.stringify(name)}`);
  }
  const named = createAgent({ name: "a.b_c-9" });
  assert.equal(named.name, "a.b_c-9");
  await named.close();
});

test("a retried message runs its turn once", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const before = ran.length;
  await textOf(session.prompt("epsilon", { messageId: "turn-e" }));
  const again = await session.prompt("epsilon", { messageId: "turn-e" }).result;
  assert.equal(again.stopReason, "end_turn");
  assert.equal(ran.length - before, 3, "the retry ran nothing");
  await agent.close();
});

// The first send of an id runs its turn; a send of the same id while that
// turn runs, or after it ended, reports the same turn as a repeat.
test("a retry while its turn runs reports it repeated, as a retry after it ended does", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  try {
    const session = agent.session();
    const before = prompted.length;
    const { holding, release } = holdStep("iota-1");
    const first = session.prompt("iota", { messageId: "turn-live" });
    await holding;
    const live = session.prompt("iota", { messageId: "turn-live" });
    await live.accepted;
    release();
    const [original, whileRunning] = await Promise.all([first.result, live.result]);
    const afterEnd = await session.prompt("iota", { messageId: "turn-live" }).result;
    assert.equal(original.repeated, undefined, "the first send is not a repeat");
    assert.equal(whileRunning.stopReason, "end_turn");
    assert.equal(whileRunning.repeated, true, "a retry while the turn runs is a repeat");
    assert.equal(afterEnd.repeated, true, "a retry after the turn ended is a repeat");
    assert.deepEqual(prompted.slice(before), ["turn-live"], "the turn ran once");
  } finally {
    await agent.close();
  }
});

// The turn's end in `readable` until it is read, or for at most 10 s.
const readableEnd = async (turn) => {
  const lines = await readLines(turn.readable, Infinity, 10_000, (read) => read.some((line) => line.type === "turn_end"));
  return lines.find((line) => line.type === "turn_end");
};

// A route that returns a retry's `readable` sends the outcome its `result`
// has, also while the turn runs.
test("a retry while its turn runs sends repeated on its readable's turn_end, as on its result", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  try {
    const session = agent.session();
    const before = prompted.length;
    const { holding, release } = holdStep("liveread-1");
    const first = session.prompt("liveread", { messageId: "turn-liveread" });
    await holding;
    const live = session.prompt("liveread", { messageId: "turn-liveread" });
    await live.accepted;
    const liveEnd = readableEnd(live);
    const firstEnd = readableEnd(first);
    release();
    const [ended, original] = await Promise.all([liveEnd, firstEnd]);
    assert.equal(ended?.stopReason, "end_turn");
    assert.equal(ended.repeated, true, "the retry's readable reports a repeat");
    assert.equal((await live.result).repeated, true, "the retry's result reports a repeat");
    assert.equal(original?.repeated, undefined, "the first send's readable is not a repeat");
    assert.deepEqual(prompted.slice(before), ["turn-liveread"], "the turn ran once");
  } finally {
    await agent.close();
  }
});

// Until a turn takes its id, the log cannot tell an earlier send that queued
// the prompt from one that failed after storing it, so a retry then follows
// the turn without `repeated`, as `FxTurnResult.repeated` says.
test("a retry while its turn waits behind another follows it once, without repeated", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  try {
    const session = agent.session();
    const before = prompted.length;
    const { holding, release } = holdStep("blocking-1");
    const blocking = session.prompt("blocking", { messageId: "turn-blocking" });
    await holding;
    const waiting = session.prompt("waiting", { messageId: "turn-waiting" });
    await waiting.accepted;
    const retry = session.prompt("waiting", { messageId: "turn-waiting" });
    await retry.accepted;
    const retryEnd = readableEnd(retry);
    release();
    const [ended, first, result] = await Promise.all([retryEnd, waiting.result, retry.result, blocking.result]);
    assert.equal(first.stopReason, "end_turn");
    assert.equal(result.stopReason, "end_turn", "the retry reports the waiting turn's outcome");
    assert.equal(result.repeated, undefined, "the turn had not started when the retry came");
    assert.equal(ended?.repeated, undefined, "the retry's readable says the same");
    assert.deepEqual(prompted.slice(before), ["turn-blocking", "turn-waiting"], "the waiting turn ran once");
  } finally {
    await agent.close();
  }
});

// A retry whose signal had already aborted stores nothing and cancels
// nothing, so it follows the turn an earlier send started as a repeat.
test("a retry with an aborted signal while its turn runs follows it as a repeat, and cancels nothing", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  try {
    const session = agent.session();
    const before = prompted.length;
    const { holding, release } = holdStep("liveabort-1");
    const first = session.prompt("liveabort", { messageId: "turn-liveabort" });
    await holding;
    const retry = session.prompt("liveabort", { messageId: "turn-liveabort", signal: AbortSignal.abort() });
    await retry.accepted;
    const retryEnd = readableEnd(retry);
    release();
    const [ended, original, result] = await Promise.all([retryEnd, first.result, retry.result]);
    assert.equal(original.stopReason, "end_turn", "the turn the retry followed was not cancelled");
    assert.equal(original.repeated, undefined, "the first send is not a repeat");
    assert.equal(result.stopReason, "end_turn");
    assert.equal(result.repeated, true, "the retry's result reports a repeat");
    assert.equal(ended?.repeated, true, "the retry's readable reports a repeat");
    assert.deepEqual(prompted.slice(before), ["turn-liveabort"], "the turn ran once");
  } finally {
    await agent.close();
  }
});

// A harness whose turns are one record each, with a checkpoint saved after
// every turn, as fx's engine saves one once its records pass a size: the
// session's checkpoints then go past every message id a checkpoint lists in
// order. Each turn it starts is in `turns`, with its input.
function checkpointingHarness(turns) {
  return () => ({
    async open({ store }) {
      await store.load();
      let key = 0;
      const turn = (turnId, input) => {
        turns.push({ turnId, input });
        const result = (async () => {
          const { cursor } = await store.append({ idempotencyKey: `${turnId}:${key++}`, data: encoder.encode(JSON.stringify(input)), marks: [{ start: turnId }, { end: true }] });
          await store.saveCheckpoint({ through: cursor, data: encoder.encode("[]") });
          return { stopReason: "end_turn", usage: {} };
        })();
        return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() {} };
      };
      return {
        prompt: (input, { turnId }) => turn(turnId, input),
        resume() { throw new Error("no turn is left open"); },
        get openTurn() { return null; },
        settled: async () => {},
        saveCheckpoint: async () => {},
        exportCheckpoint: async () => encoder.encode("[]"),
        close: async () => {},
      };
    },
  });
}

if (durabilityKind === "memory") {
  // A checkpoint listed only the newest 256 ids, so a retry of an older one
  // ran its turn again, and a delivery that looked at the log again once its
  // id was gone ran a turn with no prompt (`tests/tla/sdk/IdRetention.tla`).
  test("a retried prompt runs nothing new after any number of turns, before and after a restart", async () => {
    const turns = [];
    const createCheckpointing = createDurableAgentFactory({ harness: checkpointingHarness(turns), defaultDurability: async () => memory(), name: "createCheckpointingAgent" });
    const durability = memory();
    let agent = createCheckpointing({ durability });
    try {
      let session = agent.session("many-turns");
      const total = 300;
      for (let index = 0; index < total; index += 1) await session.prompt(`turn ${index}`, { messageId: `m${index}` }).result;
      const prompts = Array.from({ length: total }, (_, index) => `turn ${index}`);
      assert.deepEqual(turns.map(({ input }) => input), prompts, "each prompt ran one turn, its own, and no delivery ran an empty one");
      for (const messageId of ["m0", `m${total - 1}`]) {
        const again = await session.prompt("changed", { messageId }).result;
        assert.equal(again.stopReason, "end_turn");
        assert.equal(again.repeated, true, `a retry of ${messageId} reports its turn's outcome`);
      }
      await agent.close();
      agent = createCheckpointing({ durability });
      session = agent.session("many-turns");
      assert.equal((await session.prompt("changed", { messageId: "m0" }).result).repeated, true, "a retry after a restart reports its turn's outcome");
      assert.deepEqual(turns.map(({ input }) => input), prompts, "no retry ran a turn");
    } finally {
      await agent.close();
    }
  });

  test("a checkpoint keeps every id the session took, with its kind, and none a turn holds", () => {
    const entries = [];
    let head = null;
    const append = (entry) => {
      const cursor = String(entries.length + 1);
      entries.push({ cursor, entry: { ...entry, ...(entry.k === "record" ? { a: head } : {}) } });
      if (entry.k === "record") head = cursor;
    };
    const fold = () => {
      const last = entries.findLastIndex(({ entry }) => entry.k === "checkpoint");
      return foldSessionLog(last < 0 ? entries : entries.slice(Number(entries[last].entry.through)));
    };
    const input = (type, messageId) => ({ k: "input", key: `${type}:${messageId}`, type, messageId, input: messageId });
    append(input("steer", "s-old"));
    append({ k: "record", marks: [{ accepted: "s-old" }, { placed: "s-old" }] });
    append(input("prompt", "p-old"));
    append({ k: "record", marks: [{ start: "p-old" }, { end: true }] });
    append(input("steer", "s-held"));
    append({ k: "record", marks: [{ start: "open" }, { accepted: "s-held" }] });
    for (let index = 0; index < 300; index += 1) append({ k: "record", marks: [{ start: `filler-${index}` }] });
    append(checkpointEntry(fold(), { through: head, data: "", lease: null }));
    const after = fold();
    assert.equal(after.recent.includes("p-old"), false, "the old prompt is past the ordered list");
    assert.equal(after.taken("p-old"), true);
    assert.equal(after.consumedKind("p-old"), "prompt");
    assert.equal(after.taken("s-old"), true);
    assert.equal(after.consumedKind("s-old"), "steer");
    assert.equal(after.taken("filler-0"), true);
    assert.equal(after.taken("never-sent"), false);
    assert.deepEqual(messageEntries(after, { type: "prompt", messageId: "p-old", input: "again" }), [], "a retry of an old prompt writes nothing");
    assert.equal(after.consumedKind("s-old") === "steer" && after.taken("s-old"), true, "an old steer's id still names a steer");
    // The held steer is past the ordered list too, yet only `held` keeps it,
    // so its withdrawal hands it back.
    assert.deepEqual(after.heldIds, ["s-held"]);
    append({ k: "record", marks: [{ withdrawn: "s-held" }, { end: true }] });
    append(checkpointEntry(fold(), { through: head, data: "", lease: null }));
    const withdrawn = fold();
    assert.equal(withdrawn.taken("s-held"), false);
    assert.deepEqual(withdrawn.unconsumed.map(({ messageId }) => messageId), ["s-held"], "the withdrawn steer waits again");
    // A checkpoint from before `older` was kept still folds, with its list.
    const { older: _older, olderSteers: _olderSteers, ...plain } = checkpointEntry(after, { through: head, data: "", lease: null });
    const legacy = foldSessionLog([{ cursor: "1", entry: plain }]);
    assert.equal(legacy.taken("filler-299"), true);
    assert.equal(legacy.taken("p-old"), false);
  });
}

// A step a test holds until it lets it go.
function holdStep(word) {
  let started;
  let release;
  const holding = new Promise((resolve) => { started = resolve; });
  const released = new Promise((resolve) => { release = resolve; });
  holds.set(word, { started: () => started(), released });
  return { holding, release: () => { holds.delete(word); release(); } };
}

// How long a test waits for a cancel to reach the log.
const landMs = durabilityKind === "memory" ? 50 : 400;

test("a turn that ends before writing a record runs once, and the session goes on", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const before = prompted.length;
  const refused = await session.prompt("refuse", { messageId: "turn-r" }).result;
  assert.equal(refused.stopReason, "error");
  const { text, result } = await textOf(session.prompt("zeta", { messageId: "turn-z" }));
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "zeta-0 zeta-1 zeta-2");
  assert.deepEqual(prompted.slice(before), ["turn-r", "turn-z"], "the refused turn ran once");
  const again = await session.prompt("refuse", { messageId: "turn-r" }).result;
  assert.equal(again.stopReason, "error", "a retry reports the turn's own outcome");
  assert.equal(again.repeated, true);
  assert.deepEqual(prompted.slice(before), ["turn-r", "turn-z"], "the retry ran nothing");
  await agent.close();
});

test("a harness that throws instead of starting a turn is replaced, and no prompt is lost", async () => {
  const events = [];
  const agent = createAgent({ durability: await durabilityFor(), onEvent: (event) => events.push(event.type) });
  const session = agent.session();
  const before = prompted.length;
  const flakyTurn = session.prompt("flaky", { messageId: "turn-flaky" });
  await flakyTurn.accepted;
  const queued = session.prompt("eta", { messageId: "turn-eta0" });
  const { text, result } = await textOf(flakyTurn);
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "flaky-0 flaky-1 flaky-2");
  assert.equal((await queued.result).stopReason, "end_turn", "the prompt behind it ran too");
  assert.deepEqual(prompted.slice(before), ["turn-flaky", "turn-flaky", "turn-eta0"], "a new harness ran the turn");
  assert.ok(events.includes("session.error"), JSON.stringify(events));
  await agent.close();
});

test("a prompt's signal cancels its own turn, whether it runs or waits, and never another", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const before = ran.length;
  // An abort while the prompt waits behind a running turn.
  const held = holdStep("theta-1");
  const running = session.prompt("theta", { messageId: "turn-theta" });
  await held.holding;
  const waiting = new AbortController();
  const queued = session.prompt("iota", { messageId: "turn-iota", signal: waiting.signal });
  await queued.accepted;
  waiting.abort();
  await sleep(landMs);
  held.release();
  assert.equal((await running.result).stopReason, "end_turn", "the turn ahead ran to its end");
  assert.equal((await queued.result).stopReason, "cancelled");
  const retried = await session.prompt("iota", { messageId: "turn-iota" }).result;
  assert.equal(retried.stopReason, "cancelled", "a retry reports the cancel");
  // An abort while the prompt's own turn runs.
  const own = holdStep("kappa-1");
  const stopping = new AbortController();
  const kappa = session.prompt("kappa", { messageId: "turn-kappa", signal: stopping.signal });
  await own.holding;
  stopping.abort();
  assert.equal((await kappa.result).stopReason, "cancelled");
  own.release();
  // An abort after its turn ended stops nothing later.
  const ended = new AbortController();
  assert.equal((await session.prompt("lambda", { messageId: "turn-lambda", signal: ended.signal }).result).stopReason, "end_turn");
  const later = holdStep("mu-1");
  const mu = session.prompt("mu", { messageId: "turn-mu" });
  await later.holding;
  ended.abort();
  await sleep(landMs);
  later.release();
  assert.equal((await mu.result).stopReason, "end_turn");
  // A signal that had already aborted runs nothing and stores nothing, yet its `accepted` resolves with its ids.
  const nu = session.prompt("nu", { messageId: "turn-nu", signal: AbortSignal.abort() });
  assert.deepEqual(await nu.accepted, { messageId: "turn-nu", sessionId: session.id });
  assert.equal((await nu.result).stopReason, "cancelled");
  assert.deepEqual(ran.slice(before).filter((step) => /iota|nu/.test(step)), [], "the cancelled prompts ran no step");
  // Nothing named the id, so a prompt with it runs as a new turn.
  const nuAgain = session.prompt("nu again", { messageId: "turn-nu" });
  assert.equal((await nuAgain.result).stopReason, "end_turn");
  assert.notEqual((await nuAgain.result).repeated, true, "the aborted prompt left no turn to repeat");
  await agent.close();
});

// An abort withdraws a prompt only before its send begins. After that, the
// abort sends a cancel and the prompt can still be stored, then cancelled, as
// "a backed cancel displaces a pending opener ..." shows.
if (durabilityKind === "memory") {
  test("the docs of a prompt's signal name its send, not its store, as the point an abort withdraws it before", async () => {
    const docs = {
      "README.md": await readFile(new URL("../README.md", import.meta.url), "utf8"),
      "types/libfx.d.cts": await readFile(new URL("../types/libfx.d.cts", import.meta.url), "utf8"),
      "durable.js": await readFile(new URL("../durable.js", import.meta.url), "utf8"),
    };
    const points = [];
    for (const [name, text] of Object.entries(docs)) {
      const prose = text.replace(/\n\s*(?:\*|\/\/)?\s*/g, " ");
      for (const [, point] of prose.matchAll(/signal`? abort(?:s|ed) before ([^.,:;]+)/g)) points.push(`${name}: ${point}`);
    }
    assert.ok(points.length >= 5, `the docs state the rule in each place: ${JSON.stringify(points)}`);
    assert.deepEqual(points.filter((point) => !/\bsend/.test(point)), [], "each doc names the send");
    const [, acceptedDoc] = /\/\*\*((?:(?!\*\/)[^])*)\*\/\s*export interface FxAccepted\b/.exec(docs["types/libfx.d.cts"]);
    assert.doesNotMatch(acceptedDoc, /stored/, "`accepted` also resolves for a prompt never stored, and for `session.resume()`");
  });
}

if (durabilityKind === "memory") {
  test("a write that fails for a reason other than a takeover is retried", async () => {
    const durability = memory({ maxDurationMs: 1, reserveMs: 0 });
    // The backend the agent shares, with the first release it writes refused.
    const backend = durability.create();
    const open = backend.session.bind(backend);
    let refusals = 0;
    backend.session = async (id) => {
      const log = await open(id);
      return {
        ...log,
        append: async (entry) => {
          if (entry.k === "release" && refusals === 0) {
            refusals += 1;
            throw new Error("the store is briefly unavailable");
          }
          return log.append(entry);
        },
      };
    };
    const events = [];
    const agent = createAgent({ durability, onEvent: (event) => events.push(event.type) });
    const { text, result } = await textOf(agent.session().prompt("xi", { messageId: "turn-xi" }));
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "xi-0 xi-1 xi-2");
    assert.equal(refusals, 1);
    assert.ok(!events.includes("session.fenced"), "a failed write is not a takeover");
    assert.ok(events.includes("session.error"), JSON.stringify(events));
    await agent.close();
  });
}

if (durabilityKind === "local") {
  test("a session stream that cannot be read fails its view instead of waiting", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(dir);
    const durability = local({ dir });
    const worldOf = durability.world;
    const bound = (target, overrides) => new Proxy(target, {
      get(object, key) {
        if (key in overrides) return overrides[key];
        const value = object[key];
        return typeof value === "function" ? value.bind(object) : value;
      },
    });
    durability.world = async () => {
      const world = await worldOf();
      const denied = async () => { throw Object.assign(new Error("forbidden"), { status: 403 }); };
      return bound(world, { streams: bound(world.streams, { get: denied }) });
    };
    const agent = createAgent({ durability });
    const started = performance.now();
    await assert.rejects(agent.session().prompt("omicron", { messageId: "turn-o" }).result, /forbidden/);
    assert.ok(performance.now() - started < 10_000, "the view failed promptly");
    await agent.close();
  });
}

test("a turn whose harness stops under it, and the prompts behind it, still run", async () => {
  const events = [];
  const agent = createAgent({ durability: await durabilityFor(), onEvent: (event) => events.push(event.type) });
  const session = agent.session();
  const before = prompted.length;
  const first = session.prompt("halting", { messageId: "turn-halt" });
  await first.accepted;
  const behind = session.prompt("tau", { messageId: "turn-tau" });
  const { text, result } = await textOf(first);
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "halting-0 halting-1 halting-2");
  assert.equal((await behind.result).stopReason, "end_turn");
  assert.deepEqual(prompted.slice(before), ["turn-halt", "turn-halt", "turn-tau"]);
  assert.ok(events.includes("session.error"), JSON.stringify(events));
  await agent.close();
});

test("an engine that stops each time it starts a turn ends that turn, and the session goes on", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const before = prompted.length;
  const stuck = session.prompt(doomed, { messageId: "turn-doomed" });
  await stuck.accepted;
  const behind = session.prompt("psi", { messageId: "turn-psi" });
  const ended = await stuck.result;
  assert.equal(ended.stopReason, "error");
  assert.match(ended.error?.message ?? "", /stopped each of the 3 times/);
  assert.equal((await behind.result).stopReason, "end_turn", "the prompt behind it ran");
  assert.deepEqual(prompted.slice(before), ["turn-doomed", "turn-doomed", "turn-doomed", "turn-psi"]);
  await agent.close();
});

test("a turn whose engine stops after its end landed still ends for its viewers", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const { text, result } = await textOf(session.prompt("omega", { messageId: "turn-omega" }));
  assert.equal(result.stopReason, "unknown");
  assert.equal(text, "omega-0 omega-1 omega-2");
  assert.equal((await session.prompt("after", { messageId: "turn-after" }).result).stopReason, "end_turn");
  await agent.close();
});

test("a turn whose engine crashes three times ends with crash_loop, and is not resumed again", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const before = resumes.count;
  const ended = await session.prompt(crashing, { messageId: "turn-crash" }).result;
  assert.equal(ended.stopReason, "error");
  assert.equal(ended.error?.code, "crash_loop");
  assert.equal(resumes.count - before, 2, "the turn was resumed after each of its first two stops");
  assert.equal((await session.prompt("after", { messageId: "turn-after" }).result).stopReason, "end_turn");
  assert.equal(resumes.count - before, 2, "the ended turn is not resumed again");
  await agent.close();
});

test("a turn cut off at the deadline three times ends cancelled, as durable's cut-off policy says, and not as a crash loop", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const entered = { count: 0 };
  holds.set(`${cutting}-1`, { started: () => { entered.count += 1; }, released: new Promise(() => {}) });
  const durable = agent[Symbol.for("libfx.durableInternals")];
  const callsBefore = resumes.calls.length;
  const turn = textOf(session.prompt(cutting, { messageId: "turn-cutting" })).then((value) => value, (error) => ({ error }));
  for (let cut = 1; cut <= 3; cut += 1) {
    for (let waited = 0; entered.count < cut && waited < 4000; waited += 1) await sleep(5);
    assert.equal(entered.count, cut, `the held step was reached for cut-off ${cut}`);
    durable.stopAtDeadline(session.id);
  }
  holds.delete(`${cutting}-1`);
  const { text, result, error } = await turn;
  assert.equal(error, undefined, `the turn was stopped as an error: ${error?.message}`);
  assert.equal(result.stopReason, "cancelled");
  assert.equal(text, "cutting-0");
  const flags = resumes.calls.slice(callsBefore).filter((call) => call.turnId === "turn-cutting").map((call) => call.afterCutoff);
  assert.deepEqual(flags, [true, true, true], "each resume follows a cut-off");
  assert.deepEqual(ran.filter((step) => step.startsWith("turn-cutting:")), ["turn-cutting:0"], "the cut-off step never ran");
  await agent.close();
});

test("a started turn whose engine keeps stopping is cancelled, and the prompts behind it run", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const stuck = session.prompt(brittle, { messageId: "turn-brittle" });
  await stuck.accepted;
  const behind = session.prompt("zeta2", { messageId: "turn-zeta2" });
  assert.equal((await stuck.result).stopReason, "cancelled");
  assert.equal((await behind.result).stopReason, "end_turn");
  assert.equal((await session.prompt("eta2").result).stopReason, "end_turn");
  // A retry by id answers from the log.
  assert.equal((await session.prompt(brittle, { messageId: "turn-brittle" }).result).repeated, true);
  await agent.close();
});

// An agent whose first `works` engines open and whose later ones cannot,
// or, given a function, whose engines open when `opens(n)` says so, after
// the function's promise settles if it returns one.
function agentWhoseEnginesFailAfter(works, durability) {
  const scripted = scriptedHarness();
  const counts = { opens: 0 };
  const opens = typeof works === "function" ? works : (n) => n <= works;
  const create = createDurableAgentFactory({
    harness: (options) => {
      const base = scripted(options);
      return { open: async (args) => {
        counts.opens += 1;
        if (!(await opens(counts.opens))) throw new Error("no engine");
        return base.open(args);
      } };
    },
    defaultDurability: async () => memory(),
    name: "createFailingAgent",
  });
  return { agent: create({ durability }), counts };
}

// Engines stop opening within a bounded number of tries: the count holds
// still for 2.5 s, within 10 s, and stays within `limit`.
async function opensSettle(counts, limit) {
  for (let tries = 0; tries < 4; tries += 1) {
    const before = counts.opens;
    await sleep(2500);
    if (counts.opens === before) break;
  }
  const settled = counts.opens;
  await sleep(2500);
  assert.equal(counts.opens, settled, "no more engines once nothing can run");
  assert.ok(counts.opens <= limit, `opened ${counts.opens} engines`);
}

test("an engine that cannot open again fails the open turn once, then each prompt waiting", async () => {
  const { agent, counts } = agentWhoseEnginesFailAfter(1, await durabilityFor());
  const session = agent.session();
  const open = session.prompt(shattered, { messageId: "turn-dies" });
  await open.accepted;
  const behind = session.prompt("iota2", { messageId: "turn-iota2" });
  const first = await open.result;
  assert.equal(first.stopReason, "error");
  assert.match(first.error?.message ?? "", /no engine/);
  const second = await behind.result;
  assert.equal(second.stopReason, "error");
  assert.match(second.error?.message ?? "", /no engine/);
  await opensSettle(counts, 3);
  await agent.close();
});

test("a stuck turn whose engine then cannot open is not opened forever", async () => {
  const { agent, counts } = agentWhoseEnginesFailAfter(3, await durabilityFor());
  const session = agent.session();
  const ended = await session.prompt(shattered, { messageId: "turn-stuck" }).result;
  assert.equal(ended.stopReason, "error");
  await opensSettle(counts, 8);
  await agent.close();
});

test("a cancel for a turn whose engine cannot open is not retried forever", async () => {
  const { agent, counts } = agentWhoseEnginesFailAfter(1, await durabilityFor());
  const session = agent.session();
  const ended = await session.prompt(shattered, { messageId: "turn-cancelled" }).result;
  assert.equal(ended.stopReason, "error");
  await session.cancel();
  await opensSettle(counts, 8);
  await agent.close();
});

// Engines that open, except for an outage that starts once engine `after` has
// opened and lasts until the test calls `end()`. The clock never ends it: the
// engine the outage must refuse is opened by a retry libfx schedules, and a
// runner that stalls past any fixed window would open it after the window,
// so the open turn would be cancelled instead of failed. The first engine the
// outage refuses opens 2 s late, as it does on such a runner, so that an
// outage ended by the clock fails these tests every time, not now and then.
function outageAfter(after) {
  const outage = { over: false };
  const opens = async (n) => {
    if (n === after + 1) await sleep(2000);
    return n <= after || outage.over;
  };
  return { opens, end: () => { outage.over = true; } };
}

test("an outage while a stuck turn is cancelled does not halt the session", async () => {
  // Three engines stop under the turn; the next ones cannot open until the
  // test ends the outage.
  const outage = outageAfter(3);
  const { agent } = agentWhoseEnginesFailAfter(outage.opens, await durabilityFor());
  const session = agent.session();
  const stuck = await session.prompt(brittle, { messageId: "turn-outage" }).result;
  assert.equal(stuck.stopReason, "error");
  assert.match(stuck.error?.message ?? "", /no engine/);
  outage.end();
  // The next prompt's engine cancels the open turn, then runs the prompt.
  assert.equal((await session.prompt("kappa2").result).stopReason, "end_turn");
  assert.equal((await session.prompt("lambda2").result).stopReason, "end_turn");
  await agent.close();
});

test("an outage while a cancel waits does not halt the session", async () => {
  // The first engine stops under the turn; the next ones cannot open until
  // the test ends the outage.
  const outage = outageAfter(1);
  const { agent } = agentWhoseEnginesFailAfter(outage.opens, await durabilityFor());
  const session = agent.session();
  const ended = await session.prompt(brittle, { messageId: "turn-blip" }).result;
  assert.equal(ended.stopReason, "error");
  await session.cancel();
  outage.end();
  assert.equal((await session.prompt("mu2").result).stopReason, "end_turn");
  assert.equal((await session.prompt("nu2").result).stopReason, "end_turn");
  await agent.close();
});

test("a prompt after a failed open turn uses its own context and closes the failed turn cancelled", async () => {
  const opens = [];
  const resumed = [];
  let openCount = 0;
  let stoppedOnce = false;
  const create = createDurableAgentFactory({
    harness: () => {
      const base = scriptedHarness()();
      return {
        open: async (options) => {
          openCount += 1;
          opens.push(options.context);
          if (openCount === 2) throw new Error("no engine");
          const session = await base.open(options);
          return {
            ...session,
            prompt: (input, opts) => {
              if (input === "open-fail" && !stoppedOnce) {
                stoppedOnce = true;
                return chain(
                  options.store.append({ idempotencyKey: `open-fail:${opts.turnId}`, data: encoder.encode(JSON.stringify({ turnId: opts.turnId, start: true, input })), marks: [{ start: opts.turnId }] }),
                  () => scriptedTurn(async () => { throw harnessStopped("the engine exited mid-turn"); }, () => {}),
                );
              }
              return session.prompt(input, opts);
            },
            resume: (opts) => {
              resumed.push({ id: session.openTurn?.id ?? null, cancelled: opts?.cancelled === true });
              return session.resume(opts);
            },
            get openTurn() { return session.openTurn; },
          };
        },
      };
    },
    defaultDurability: async () => memory(),
    name: "createOpenFailedAgent",
  });
  const agent = create({ durability: await durabilityFor() });
  try {
    const first = agent.session(undefined, { context: { user: "first" } });
    const failedTurn = await first.prompt("open-fail", { messageId: "turn-open-fail" }).result;
    assert.equal(failedTurn.stopReason, "error");
    assert.match(failedTurn.error?.message ?? "", /no engine/);
    const second = agent.session(first.id, { context: { user: "second" } });
    const next = await second.prompt("after-fail", { messageId: "turn-after-fail" }).result;
    assert.equal(next.stopReason, "end_turn");
    assert.deepEqual(opens[2], { user: "second" }, "the engine reopened with the next prompt's context");
    assert.deepEqual(resumed, [{ id: "turn-open-fail", cancelled: true }], "the failed open turn was closed once as cancelled");
    const lines = await readLines(first.stream(0), 64, 100);
    assert.deepEqual(lines.filter((line) => line.type === "turn_resume" && line.messageId === "turn-open-fail"), [], "no turn_resume emitted for the failed open turn");
    assert.deepEqual(
      lines.filter((line) => line.type === "turn_end" && line.messageId === "turn-open-fail").map((line) => line.stopReason),
      ["error"],
      "no duplicate turn_end emitted for the failed open turn",
    );
  } finally {
    await agent.close();
  }
});

// `tests/tla/sdk/CancelMark.tla` `Resume` with the log's cancel: planted bug
// resume_then_cancel, where the worker resumed the turn and only then
// cancelled it, so one model request could go out first.
test("a cancel the log holds for the open turn ends it at its resume, and no step of it runs", async () => {
  // The first engine stops under the turn; the next ones cannot open until
  // the test ends the outage, so the cancel lands while no engine runs.
  const outage = outageAfter(1);
  const { agent } = agentWhoseEnginesFailAfter(outage.opens, await durabilityFor());
  const session = agent.session();
  const ended = await session.prompt(stall, { messageId: "turn-stall" }).result;
  assert.equal(ended.stopReason, "error");
  await session.cancel();
  const resumesBefore = resumes.calls.length;
  const ranBefore = ran.length;
  outage.end();
  assert.equal((await session.prompt("xi2").result).stopReason, "end_turn");
  const resumed = resumes.calls.slice(resumesBefore).filter((call) => call.turnId === "turn-stall");
  assert.deepEqual(resumed.map((call) => call.cancelled), [true], "the open turn was resumed once, as cancelled");
  assert.deepEqual(ran.slice(ranBefore).filter((step) => step.startsWith("turn-stall:")), [], "no step of the cancelled turn ran");
  await agent.close();
});

test("a lone started turn whose engine stops even when cancelled ends, and the session refuses more turns", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const ended = await session.prompt(shattered, { messageId: "turn-shattered" }).result;
  assert.equal(ended.stopReason, "error");
  assert.match(ended.error?.message ?? "", /even to cancel it/);
  // Later prompts end with an error without starting an engine.
  const engines = opened.count;
  const later = await session.prompt("theta2").result;
  assert.equal(later.stopReason, "error");
  assert.match(later.error?.message ?? "", /open turn cannot continue/);
  assert.equal(opened.count, engines, "no engine started");
  const retried = await Promise.race([
    session.prompt(shattered, { messageId: "turn-shattered" }).result,
    sleep(5000).then(() => { throw new Error("the retry did not answer"); }),
  ]);
  assert.equal(retried.repeated, true);
  assert.equal(retried.stopReason, "error");
  await agent.close();
});

test("a turn whose end is still landing when its engine stops ends as unknown", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const { text, result } = await textOf(session.prompt("late", { messageId: "turn-late" }));
  assert.equal(result.stopReason, "unknown");
  assert.equal(text, "late-0 late-1 late-2");
  assert.equal((await session.prompt("after late", { messageId: "turn-after-late" }).result).stopReason, "end_turn");
  await agent.close();
});

test("a World stream that takes forever to cancel holds no view or retry", async () => {
  if (durabilityKind !== "local") return;
  // As Vercel's live stream reads can: cancelling one never settles.
  const base = await durabilityFor();
  const stalled = {
    ...base,
    world: async () => {
      const world = await base.world();
      const get = world.streams.get.bind(world.streams);
      const streams = Object.assign(Object.create(world.streams), {
        async get(...args) {
          const reader = (await get(...args)).getReader();
          return new ReadableStream({
            async pull(controller) {
              const { value, done } = await reader.read();
              if (done) controller.close();
              else controller.enqueue(value);
            },
            cancel: () => new Promise(() => {}),
          });
        },
      });
      return Object.assign(Object.create(world), { streams });
    },
  };
  const agent = createAgent({ durability: stalled });
  const session = agent.session();
  const within = (promise, label) => Promise.race([promise, sleep(5000).then(() => { throw new Error(`${label} did not finish`); })]);
  const turn = session.prompt("xi2", { messageId: "turn-xi2" });
  // Its readable closes once the turn ends.
  const reader = turn.readable.getReader();
  await within((async () => { for (;;) { const { done } = await reader.read(); if (done) return; } })(), "the view's readable");
  assert.equal((await turn.result).stopReason, "end_turn");
  const again = await within(session.prompt("xi2", { messageId: "turn-xi2" }).result, "the retry");
  assert.equal(again.repeated, true);
  assert.equal(again.stopReason, "end_turn");
  await agent.close();
});

test("a prompt sent when the last turn ends starts without waiting for its engine to shut down", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  closeDelay.ms = 1500;
  try {
    assert.equal((await session.prompt("first", { messageId: "turn-first" }).result).stopReason, "end_turn");
    const sent = performance.now();
    const { text, result } = await textOf(session.prompt("second", { messageId: "turn-second" }));
    const took = performance.now() - sent;
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "second-0 second-1 second-2");
    assert.ok(took < 1000, `the next turn waited ${took.toFixed(0)}ms for the last one's engine to shut down`);
  } finally {
    closeDelay.ms = 0;
  }
  // The agent still waits for every engine it started on close.
  await agent.close();
});

// A World durability that tells `onRead(from)` where each stream read starts.
function watchingReads(base, onRead) {
  return {
    ...base,
    world: async () => {
      const world = await base.world();
      const get = world.streams.get.bind(world.streams);
      const streams = Object.assign(Object.create(world.streams), {
        get(runId, name, from, ...rest) {
          onRead(from);
          return get(runId, name, from, ...rest);
        },
      });
      return Object.assign(Object.create(world), { streams });
    },
  };
}

if (durabilityKind === "queue") {
  test("on a World with the in-band fence, a worker's chained entries go in-band, and one that continues a superseded head is refused before it lands", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fence-"));
    dirs.push(dir);
    const { durability, fence } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
    const agent = createAgent({ durability });
    const internals = agent[Symbol.for("libfx.durableInternals")];
    const session = agent.session();
    assert.equal((await textOf(session.prompt("omicron"))).result.stopReason, "end_turn");
    for (let tries = 0; internals.liveWorkers() > 0; tries += 1) {
      assert.ok(tries < 200, "the worker never let go");
      await sleep(10);
    }
    // The worker's chained entries went in-band, each expecting the count
    // the one before it left, from the run's creation on; its input, turn end
    // and any checkpoint went out-of-band.
    const writes = fence.creates
      .filter((create) => create.runId === session.id && create.data?.eventType === "step_created")
      .map((create) => ({ entry: JSON.parse(decoder.decode(create.data.eventData.input)), params: create.params ?? {} }));
    const isChained = ({ entry }) => entry.k === "lease" || entry.k === "record" || entry.k === "release";
    const chained = writes.filter(isChained);
    assert.ok(chained.length >= 3, JSON.stringify(writes.map(({ entry }) => entry.k)));
    assert.deepEqual(chained.map(({ params }) => [params.inBand, params.expectedSeqInBand]), chained.map((_, index) => [true, 1 + index]));
    assert.deepEqual(writes.filter((write) => !isChained(write)).map(({ params }) => params.inBand), writes.filter((write) => !isChained(write)).map(() => undefined));
    // Two workers that read the same head both continue it: the World takes
    // the first, and refuses the second before any of it is written.
    const first = await internals.openLog(session.id);
    const second = await internals.openLog(session.id);
    const { head } = foldSessionLog(await first.read());
    assert.equal(foldSessionLog(await second.read()).head, head);
    const lease = (holder) => ({ k: "lease", a: head, holder, epoch: 90, expiresAt: Date.now() + 60_000, pid: 1, host: "test" });
    const won = await first.append(lease("wkr_first"));
    await assert.rejects(second.append(lease("wkr_second")), (error) => error.code === "FX_FENCED");
    const continuing = (await first.read()).filter(({ entry }) => entry.k === "lease" && entry.a === head).map(({ entry }) => entry.holder);
    assert.deepEqual(continuing, ["wkr_first"], "the refused lease never landed");
    // The worker that won goes on from its own write.
    await first.append({ k: "release", a: won, holder: "wkr_first" });
    assert.equal(foldSessionLog(await second.read()).lastLease, null);
    await agent.close();
  });

  test("checkpoint-fence: in-band World rejects superseded checkpoints and keeps following writes in sync", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-cp-fence-"));
    dirs.push(dir);
    const { durability, fence } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
    const agent = createAgent({ durability });
    try {
      const internals = agent[Symbol.for("libfx.durableInternals")];
      const session = agent.session();
      assert.equal((await textOf(session.prompt("tau"))).result.stopReason, "end_turn");
      for (let tries = 0; internals.liveWorkers() > 0; tries += 1) {
        assert.ok(tries < 200, "the worker never let go");
        await sleep(10);
      }
      const first = await internals.openLog(session.id);
      const second = await internals.openLog(session.id);
      const h0 = foldSessionLog(await first.read()).head;
      const h1 = await first.append({ k: "lease", a: h0, holder: "wkr_a", epoch: 10, expiresAt: Date.now() + 60_000, pid: 1, host: "test" });
      const h2 = await first.append({ k: "record", a: h1, data: "", marks: [{ start: "t1" }] });
      await first.append({ k: "checkpoint", a: h2, through: h2, data: "Y3Ax", pending: [], recent: ["t1"], lease: { holder: "wkr_a", epoch: 10 } });
      // A following record and release continue `h2` without self-fencing.
      const h3 = await first.append({ k: "record", a: h2, data: "", marks: [{ end: true }] });
      await first.append({ k: "checkpoint", a: h3, through: h3, data: "Y3Ay", pending: [], recent: ["t1"], lease: { holder: "wkr_a", epoch: 10 } });
      assert.equal(foldSessionLog(await second.read()).head, h3);
      await first.append({ k: "release", a: h3, holder: "wkr_a" });
      const beforeCreates = fence.creates.length;
      await assert.rejects(
        second.append({ k: "checkpoint", a: h3, through: h3, data: "c3RhbGU=", pending: [], recent: ["t1"], lease: { holder: "wkr_b", epoch: 9 } }),
        (error) => error.code === "FX_FENCED",
      );
      assert.ok(fence.creates.slice(beforeCreates).some((c) => c.params?.inBand === true), "fenced checkpoint went in-band");
      const raw = await first.readSince("0");
      assert.equal(raw.some(({ entry }) => entry.k === "checkpoint" && entry.data === "c3RhbGU="), false, "superseded checkpoint never landed");
      assert.equal(foldSessionLog(await first.read()).lastLease, null);
    } finally {
      await agent.close();
    }
  });

  test("checkpoint-fence: fenced saveCheckpoint between read and append suppresses release on yield and turn end", async () => {
    for (const mode of ["yielded", "end"]) {
      const dir = await mkdtemp(join(tmpdir(), `libfx-cp-race-${mode}-`));
      dirs.push(dir);
      const { durability: base, fence } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
      const [durability, writes] = holdWrites(base, (entry) => entry.k === "checkpoint");
      let cpError = null;
      let settledCalls = 0;
      let recCursor = null;
      let storeRef = null;
      let workerHolder = null;
      const factory = createDurableAgentFactory({
        harness: () => ({
          async open({ store }) {
            storeRef = store;
            await store.load();
            return {
              prompt(_input, { turnId }) {
                const result = (async () => {
                  const marks = mode === "yielded" ? [{ start: turnId }] : [{ start: turnId }, { end: true }];
                  recCursor = (await store.append({ idempotencyKey: `r:${mode}`, data: encoder.encode("ok"), marks })).cursor;
                  return { stopReason: mode === "yielded" ? "yielded" : "end_turn", usage: {} };
                })();
                return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() {} };
              },
              resume() { throw new Error("unexpected resume"); },
              get openTurn() { return null; },
              settled: async () => {
                settledCalls += 1;
                if (mode === "end" && settledCalls === 2) {
                  await storeRef.saveCheckpoint({ through: recCursor, data: encoder.encode("late-end") }).catch((e) => { cpError = e; });
                }
              },
              saveCheckpoint: async () => {
                if (mode === "yielded") {
                  await storeRef.saveCheckpoint({ through: recCursor, data: encoder.encode("late-yield") }).catch((e) => { cpError = e; });
                }
              },
              exportCheckpoint: async () => encoder.encode("[]"),
              close: async () => {},
            };
          },
        }),
        defaultDurability: async () => durability,
        name: `cpRace_${mode}`,
      });
      const events = [];
      const agent = factory({ durability, onEvent: (e) => events.push(e.type) });
      try {
        const internals = agent[Symbol.for("libfx.durableInternals")];
        const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
        let ts = "";
        for (let rest = Date.now(), i = 0; i < 10; i += 1, rest = Math.floor(rest / 32)) ts = alphabet[rest % 32] + ts;
        const sessionId = `wrun_${ts}000000000CPRACE${mode === "yielded" ? "Y" : "E"}`;
        const rival = await internals.openLog(sessionId);
        await rival.append({ k: "input", key: "prompt:p1", type: "prompt", messageId: "p1", agent: "default", input: "go" });
        const delivery = internals.deliver({ sessionId, type: "prompt", messageId: "p1" });
        await writes.next();
        // Checkpoint read already passed; rival takes over before append lands.
        const cur = foldSessionLog(await rival.read());
        workerHolder = cur.lastLease?.holder;
        assert.ok(workerHolder, `${mode}: worker holds lease`);
        assert.equal(cur.head, recCursor, `${mode}: head is worker's record`);
        const rivalLease = await rival.append({ k: "lease", a: recCursor, holder: "wkr_rival", epoch: cur.lastEpoch + 1, expiresAt: Date.now() + 60_000, pid: 2, host: "rival" });
        writes.release();
        await delivery;
        for (let tries = 0; internals.liveWorkers() > 0; tries += 1) {
          assert.ok(tries < 200, `${mode}: worker did not exit`);
          await sleep(10);
        }
        assert.equal(cpError?.code, "FX_FENCED", `${mode}: saveCheckpoint got FX_FENCED`);
        assert.ok(events.includes("session.fenced"), `${mode}: worker reported session.fenced`);
        const stepCreates = fence.creates
          .filter((c) => c.runId === sessionId && c.data?.eventType === "step_created")
          .map((c) => ({ entry: JSON.parse(decoder.decode(c.data.eventData.input)), inBand: c.params?.inBand }));
        const cpCreates = stepCreates.filter((c) => c.entry.k === "checkpoint");
        assert.ok(cpCreates.length >= 1 && cpCreates.every((c) => c.inBand === true), `${mode}: checkpoint went in-band`);
        const workerReleases = stepCreates.filter((c) => c.entry.k === "release" && c.entry.holder === workerHolder);
        assert.deepEqual(workerReleases, [], `${mode}: fenced worker never sends release (in-band or out-of-band)`);
        const raw = await rival.readSince("0");
        assert.equal(raw.some(({ entry }) => entry.k === "checkpoint"), false, `${mode}: rejected checkpoint never landed`);
        assert.equal(foldSessionLog(raw).head, rivalLease, `${mode}: rival remains head`);
      } finally {
        writes.release();
        await agent.close();
      }
    }
  });

  test("a worker that read the head while its in-band count was settling still continues it", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fence-settle-"));
    dirs.push(dir);
    const { durability } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000, inBandFence: { settleMs: 300 } });
    const agent = createAgent({ durability });
    const internals = agent[Symbol.for("libfx.durableInternals")];
    const session = agent.session();
    assert.equal((await textOf(session.prompt("pi"))).result.stopReason, "end_turn");
    for (let tries = 0; internals.liveWorkers() > 0; tries += 1) {
      assert.ok(tries < 200, "the worker never let go");
      await sleep(10);
    }
    const first = await internals.openLog(session.id);
    const { head } = foldSessionLog(await first.read());
    const lease = { k: "lease", a: head, holder: "wkr_first", epoch: 90, expiresAt: Date.now() + 60_000, pid: 1, host: "test" };
    const writing = first.append(lease);
    // A second worker reads after the lease is published, but before the
    // World counts it.
    const second = await internals.openLog(session.id);
    let seen = null;
    for (let tries = 0; seen === null; tries += 1) {
      assert.ok(tries < 100, "the lease never showed");
      const { head: now } = foldSessionLog(await second.read());
      if (now !== head) seen = now;
      else await sleep(5);
    }
    assert.equal(seen, await writing);
    // Nothing else continued the lease, so the release goes through.
    const released = await second.append({ k: "release", a: seen, holder: "wkr_first" });
    assert.equal(foldSessionLog(await first.read()).head, released);
    // One that continues a head another worker continued is still refused.
    await assert.rejects(first.append({ k: "release", a: seen, holder: "wkr_first" }), (error) => error.code === "FX_FENCED");
    await agent.close();
  });
}

if (durabilityKind === "queue") {
  test("where the queue holds sessions, a prompt runs in the request that took it, and its queued message waits as a backstop", async () => {
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    for (const [input, maxDurationMs] of [["nu", 60_000], ["xi3", 300]]) {
      const dir = await mkdtemp(join(tmpdir(), "libfx-in-request-"));
      dirs.push(dir);
      const waited = [];
      const { durability, broker } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs, reserveMs: 100, waitUntil: (work) => waited.push(work) });
      const agent = createAgent({ durability });
      const session = agent.session();
      // With the short deadline, a step outlasts the request.
      if (maxDurationMs < 1000) {
        const slow = holdStep(`${input}-1`);
        void slow.holding.then(() => setTimeout(slow.release, 600));
      }
      const { text, result } = await textOf(session.prompt(input, { messageId: `turn-${input}` }));
      assert.equal(result.stopReason, "end_turn");
      assert.equal(text, [0, 1, 2].map((step) => `${input}-${step}`).join(" "));
      // The queue's first copy of the prompt is the backstop, and the turn
      // ran before any delivery of it.
      const [backstop, ...after] = broker.sent.filter((message) => message.payload?.input?.messageId === `turn-${input}`);
      assert.equal(backstop.attempt, 0, "the backstop waited");
      if (maxDurationMs < 1000) {
        assert.ok(after.length > 0, "a turn longer than the request went on in a fresh message");
      } else {
        assert.equal(after.length, 0, "the request ran the whole turn");
        // The request's lease names the backstop, so if the request had died,
        // the backstop's delivery would take the session over.
        assert.deepEqual((await internals(agent).lastLease(session.id)).delivery, { messageId: backstop.id, attempt: 0 });
      }
      assert.equal(waited.length, 1, "the request's run went to waitUntil");
      assert.equal(await waited[0], undefined);
      for (let tries = 0; internals(agent).liveWorkers() > 0; tries += 1) {
        assert.ok(tries < 200, "the request's worker never let go");
        await sleep(10);
      }
      // The backstop, delivered at last, finds nothing to do.
      const ranBefore = ran.length;
      broker.lapse(backstop);
      for (let tries = 0; broker.held(() => true).some((message) => message.id === backstop.id); tries += 1) {
        assert.ok(tries < 200, "the backstop was never acknowledged");
        await sleep(10);
      }
      assert.equal(backstop.attempt, 1);
      assert.equal(ran.length, ranBefore, "the backstop ran nothing");
      assert.deepEqual(JSON.parse(decoder.decode(await session.checkpoint())), [0, 1, 2].map((step) => `${input}-${step}`));
      await agent.close();
    }
  });

  test("an image prompt run in the request reads its image from the store, and no queued copy holds it", async () => {
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    for (const maxDurationMs of [60_000, 300]) {
      const dir = await mkdtemp(join(tmpdir(), "libfx-in-request-image-"));
      dirs.push(dir);
      const waited = [];
      const { durability, broker } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs, reserveMs: 100, waitUntil: (work) => waited.push(work) });
      const { agent, seen } = recordingAgent(durability);
      const session = agent.session();
      // With the short deadline, a step outlasts the request.
      if (maxDurationMs < 1000) {
        const slow = holdStep("image-1");
        void slow.holding.then(() => setTimeout(slow.release, 600));
      }
      const messageId = `turn-image-${maxDurationMs}`;
      const turn = session.prompt([{ type: "text", text: "look" }, image], { messageId });
      assert.equal((await turn.result).stopReason, "end_turn");
      assert.equal(waited.length, 1, "the request ran the turn");
      assert.deepEqual(seen, [[{ type: "text", text: "look" }, image]], "with its image, read once");
      const sent = broker.sent.filter((message) => message.payload?.input?.messageId === messageId);
      assert.equal(sent[0].attempt, 0, "the backstop waited");
      if (maxDurationMs < 1000) assert.ok(sent.length > 1, "a turn longer than the request went on in a fresh message");
      for (const message of sent) {
        const payload = JSON.stringify(message.payload);
        assert.ok(!payload.includes(png), "a queued copy holds none of the image");
      }
      await waited[0];
      for (let tries = 0; internals(agent).liveWorkers() > 0; tries += 1) {
        assert.ok(tries < 200, "the request's worker never let go");
        await sleep(10);
      }
      // The backstop, delivered at last, runs nothing.
      broker.lapse(sent[0]);
      for (let tries = 0; broker.held(() => true).some((message) => message.id === sent[0].id); tries += 1) {
        assert.ok(tries < 200, "the backstop was never acknowledged");
        await sleep(10);
      }
      assert.equal(seen.length, 1, "the backstop ran nothing");
      await agent.close();
    }
  });
}

test("a reconnect reads the stream from its cursor's line, not its start", async () => {
  if (durabilityKind === "memory") return;
  const starts = [];
  const agent = createAgent({ durability: watchingReads(await durabilityFor(), (from) => starts.push(from)) });
  const session = agent.session();
  assert.equal((await session.prompt("rho", { messageId: "turn-rho" }).result).stopReason, "end_turn");
  const lines = await readLines(session.stream(0), 8);
  starts.length = 0;
  const later = await readLines(session.stream(lines[2].cursor), 8);
  assert.deepEqual(later, lines.slice(3), "a reconnect from a cursor shows the lines after it");
  assert.deepEqual(starts, [lines[2].cursor - 1], "the read starts at the cursor's own line");
  await agent.close();
});

test("each prompt's turn runs with its own caller's context, resumed or not", async () => {
  const seen = [];
  const contextual = createDurableAgentFactory({
    harness: () => {
      const base = scriptedHarness()();
      return { open: async (options) => { const session = await base.open(options); return { ...session, prompt: (input, opts) => { seen.push([input, options.context]); return session.prompt(input, opts); }, resume: (opts) => { seen.push(["resume", options.context]); return session.resume(opts); }, get openTurn() { return session.openTurn; } }; } };
    },
    defaultDurability: async () => memory(),
  });
  const agent = contextual({ durability: await durabilityFor({ maxDurationMs: 1, reserveMs: 0 }) });
  const opened = agent.session(undefined, { context: { user: "a" } });
  assert.equal((await opened.prompt("upsilon").result).stopReason, "end_turn");
  const id = opened.id;
  assert.equal((await agent.session(id).prompt("phi").result).stopReason, "end_turn");
  assert.equal((await agent.session(id, { context: { user: "b" } }).prompt("chi").result).stopReason, "end_turn");
  assert.deepEqual(seen.filter(([input]) => input === "upsilon").map(([, c]) => c), [{ user: "a" }]);
  assert.deepEqual(seen.filter(([input]) => input === "phi").map(([, c]) => c), [null], "a call without context passes none");
  assert.deepEqual(seen.filter(([input]) => input === "chi").map(([, c]) => c), [{ user: "b" }]);
  // A steer to an idle session starts a turn with the steering call's context.
  await agent.session(id, { context: { user: "s" } }).steer("guide");
  assert.equal((await agent.session(id).prompt("after guide").result).stopReason, "end_turn");
  assert.deepEqual(seen.filter(([input]) => input === "guide").map(([, c]) => c), [{ user: "s" }]);
  // Every turn yielded at each step; each resume ran with its own turn's context.
  const order = seen.map(([input, context]) => `${input}:${JSON.stringify(context)}`);
  for (const [word, context] of [["upsilon", { user: "a" }], ["phi", null], ["chi", { user: "b" }]]) {
    const at = order.indexOf(`${word}:${JSON.stringify(context)}`);
    assert.deepEqual(order.slice(at + 1, at + 3), [`resume:${JSON.stringify(context)}`, `resume:${JSON.stringify(context)}`], `${word} resumed with its own context`);
  }
  await agent.close();
});

test("each prompt's turn runs with its session object's settings, resumed or not", async () => {
  const seen = [];
  const configurable = createDurableAgentFactory({
    harness: () => {
      const base = scriptedHarness()();
      return {
        settings: ({ model }) => (model === undefined ? undefined : { model }),
        open: async (options) => {
          const session = await base.open(options);
          const ran = options.settings ?? null;
          return { ...session, prompt: (input, opts) => { seen.push([input, ran]); return session.prompt(input, opts); }, resume: (opts) => { seen.push(["resume", ran]); return session.resume(opts); }, get openTurn() { return session.openTurn; } };
        },
      };
    },
    defaultDurability: async () => memory(),
  });
  const agent = configurable({ durability: await durabilityFor({ maxDurationMs: 1, reserveMs: 0 }) });
  const opened = agent.session(undefined, { model: "m1" });
  assert.equal((await opened.prompt("upsilon").result).stopReason, "end_turn");
  const id = opened.id;
  assert.equal((await agent.session(id).prompt("phi").result).stopReason, "end_turn");
  assert.equal((await agent.session(id, { model: "m2" }).prompt("chi").result).stopReason, "end_turn");
  assert.deepEqual(seen.filter(([input]) => input === "upsilon").map(([, s]) => s), [{ model: "m1" }]);
  assert.deepEqual(seen.filter(([input]) => input === "phi").map(([, s]) => s), [null], "a call without settings runs with the agent's");
  assert.deepEqual(seen.filter(([input]) => input === "chi").map(([, s]) => s), [{ model: "m2" }]);
  // Every turn yielded at each step; each resume ran with its own turn's settings.
  const order = seen.map(([input, settings]) => `${input}:${JSON.stringify(settings)}`);
  for (const [word, settings] of [["upsilon", { model: "m1" }], ["phi", null], ["chi", { model: "m2" }]]) {
    const at = order.indexOf(`${word}:${JSON.stringify(settings)}`);
    assert.deepEqual(order.slice(at + 1, at + 3), [`resume:${JSON.stringify(settings)}`, `resume:${JSON.stringify(settings)}`], `${word} resumed with its own settings`);
  }
  // A harness's refusal reaches the caller when the session object is made.
  const strict = createDurableAgentFactory({
    harness: () => ({ ...scriptedHarness()(), settings: () => { throw new TypeError("no such model"); } }),
    defaultDurability: async () => memory(),
  })({ durability: await durabilityFor() });
  assert.throws(() => strict.session(undefined, { model: "nope" }), /^TypeError: no such model$/);
  await strict.close();
  await agent.close();
});

// A real 1x1 PNG, as a caller would send it.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
const pngBytes = Uint8Array.from(atob(png), (char) => char.charCodeAt(0));
const image = { type: "image", data: png, mimeType: "image/png" };
// An image block of its own: the PNG with byte `n` after it, so its name is
// new and storing it writes it.
const imageOf = (n) => ({ type: "image", data: Buffer.from([...pngBytes, n]).toString("base64"), mimeType: "image/png" });
// An agent whose harness records each prompt input it is handed, and runs an
// image prompt as the word "image"; with `refuseFirst`, its first prompt
// throws, as a harness that cannot run a turn does.
function recordingAgent(durability, { refuseFirst = false } = {}) {
  const seen = [];
  let refusals = refuseFirst ? 1 : 0;
  const agent = createDurableAgentFactory({
    harness: () => {
      const base = scriptedHarness()();
      return {
        open: async (options) => {
          const session = await base.open(options);
          return {
            ...session,
            prompt: (input, opts) => {
              seen.push(input);
              if (refusals > 0) {
                refusals -= 1;
                throw new Error("the harness stopped");
              }
              return session.prompt(typeof input === "string" ? input : "image", opts);
            },
            get openTurn() { return session.openTurn; },
          };
        },
      };
    },
    defaultDurability: async () => memory(),
  })({ durability });
  return { agent, seen };
}
const kinds = (seen) => seen.map((input) => (typeof input === "string" ? input : "image"));

test("a durable prompt carries image data as base64: bytes and files throw from prompt(), and nothing is queued", async () => {
  const { agent, seen } = recordingAgent(await durabilityFor());
  const session = agent.session();
  const refused = [
    { type: "image", data: 42, mimeType: "image/png" },
    { type: "image", data: new Uint8Array(pngBytes), mimeType: "image/png" },
    { type: "image", data: new Uint8Array(pngBytes).buffer, mimeType: "image/png" },
    { type: "image", data: new Blob([pngBytes], { type: "image/png" }) },
    { type: "image", data: new File([pngBytes], "shot.png", { type: "image/png" }) },
  ];
  for (const block of refused) {
    assert.throws(
      () => session.prompt([{ type: "text", text: "look" }, block]),
      (error) => error instanceof TypeError && /^a durable prompt carries image data as a base64 string$/.test(error.message),
    );
  }
  const turn = session.prompt([{ type: "text", text: "look" }, image, { ...image, sourceRef: "uploads:shot" }]);
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.deepEqual(seen, [[{ type: "text", text: "look" }, image, { ...image, sourceRef: "uploads:shot" }]], "base64 passes as given");
  await agent.close();
});

test("a prompt storing its image is stored before the prompts made after it, and a failed image write stores nothing", async () => {
  const fault = { writeMs: 150 };
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), fault));
  const session = agent.session();
  const first = session.prompt([imageOf(1)]);
  const second = session.prompt("second");
  assert.deepEqual([(await first.result).stopReason, (await second.result).stopReason], ["end_turn", "end_turn"]);
  assert.deepEqual(kinds(seen), ["image", "second"]);
  fault.failWrites = 1;
  const failing = session.prompt([imageOf(2)]);
  const after = session.prompt("after");
  await assert.rejects(failing.accepted, /^Error: the store is full$/);
  await assert.rejects(failing.result, /^Error: the store is full$/);
  assert.equal((await after.result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["image", "second", "after"], "the failed write stored no turn, and the prompt behind it ran");
  await agent.close();
});

test("a prompt's signal or the agent closing while its image is stored keeps its turn from running", async () => {
  const fault = { writeMs: 400 };
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), fault));
  const session = agent.session();
  const controller = new AbortController();
  const cancelled = session.prompt([imageOf(3)], { messageId: "turn-store", signal: controller.signal });
  await sleep(20);
  const aborted = Date.now();
  controller.abort();
  await cancelled.accepted;
  assert.equal((await cancelled.result).stopReason, "cancelled");
  assert.ok(Date.now() - aborted < 300, "the prompt stopped waiting for its image write at once");
  // Neither the prompt nor a cancel naming it was stored: its id runs anew.
  assert.equal((await session.prompt("after", { messageId: "turn-store" }).result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["after"]);
  fault.writeMs = 150;
  const closing = session.prompt([imageOf(4)]);
  await agent.close();
  await assert.rejects(closing.accepted, /agent is closed/);
  await assert.rejects(closing.result, /agent is closed/);
  assert.deepEqual(kinds(seen), ["after"]);
});

test("a closed agent's sessions take no new work, and the agent that replaced it runs its turn on", async () => {
  const durability = await durabilityFor();
  const closing = createAgent({ durability });
  const old = closing.session();
  await textOf(old.prompt("alpha", { messageId: "turn-before-close" }));
  await closing.close();
  const replacement = createAgent({ durability });
  try {
    const session = replacement.session(old.id);
    const { holding, release } = holdStep("omicron-1");
    const running = textOf(session.prompt("omicron", { messageId: "turn-replacement" }));
    await holding;
    try {
      assert.throws(() => old.prompt("from the closed agent"), /agent is closed/);
      assert.throws(() => old.resume(), /agent is closed/);
      assert.throws(() => old.stream(0), /agent is closed/);
      await assert.rejects(old.steer("from the closed agent"), /agent is closed/);
      await assert.rejects(old.cancel(), /agent is closed/);
      await assert.rejects(old.checkpoint(), /agent is closed/);
    } finally {
      release();
    }
    const { text, result } = await running;
    assert.equal(result.stopReason, "end_turn", "the closed agent's cancel stopped no turn");
    assert.equal(text, "omicron-0 omicron-1 omicron-2");
    const entries = await (await replacement[Symbol.for("libfx.durableInternals")].openLog(old.id)).read();
    assert.deepEqual(entries.filter(({ entry }) => entry.k === "input").map(({ entry }) => entry.messageId), ["turn-before-close", "turn-replacement"], "the closed agent stored nothing");
  } finally {
    await replacement.close();
  }
});

test("a steer sent as its agent closes is still stored", async () => {
  const durability = await durabilityFor();
  const closing = createAgent({ durability });
  const session = closing.session();
  await textOf(session.prompt("alpha", { messageId: "turn-first" }));
  const steering = session.steer("one more", { messageId: "steer-at-close" });
  await closing.close();
  assert.deepEqual(await steering, { messageId: "steer-at-close" });
  const replacement = createAgent({ durability });
  try {
    const entries = await (await replacement[Symbol.for("libfx.durableInternals")].openLog(session.id)).read();
    assert.ok(entries.some(({ entry }) => entry.k === "input" && entry.messageId === "steer-at-close"), "the steer was stored");
  } finally {
    await replacement.close();
  }
});

if (durabilityKind === "memory") {
  // The queue of a memory() durability that no agent listens to any more
  // delivered a message sent after the close every 10 ms, forever: a closed
  // agent's session cancel or steer, or a prompt's own cancel.
  test("a closed agent leaves nothing queued that keeps its process alive", async () => {
    const script = `
      import { createDurableAgentFactory, memory } from ${JSON.stringify(new URL("../durable.js", import.meta.url).href)};
      const harness = () => ({ open: async () => ({ prompt() { throw new Error("no turns"); }, resume() { throw new Error("no turns"); }, openTurn: null, settled: async () => {}, saveCheckpoint: async () => {}, exportCheckpoint: async () => new Uint8Array(), close: async () => {} }) });
      const durability = memory();
      const agent = createDurableAgentFactory({ harness: () => harness(), defaultDurability: async () => memory() })({ durability });
      const session = agent.session("closed");
      await agent.newSessionId();
      await agent.close();
      await session.cancel().catch(() => {});
      await session.steer("late").catch(() => {});
      await durability.create().queue.send({ type: "cancel", messageId: "late-cancel", sessionId: "closed", agent: "default" });
    `;
    // Node kills a child still running after `timeout`.
    const child = spawn(process.execPath, ["--input-type=module", "-e", script], { stdio: "ignore", timeout: 10_000, killSignal: "SIGKILL" });
    const [code, signal] = await new Promise((resolve) => child.on("exit", (...exit) => resolve(exit)));
    assert.equal(signal, null, "the process exited on its own once its work was done");
    assert.equal(code, 0);
  });

  // A delayed send held a timer for its whole delay before the delivery
  // found nobody to deliver to and dropped the message.
  test("a delayed message sent once the last agent closed keeps no timer", async () => {
    const script = `
      import { createDurableAgentFactory, memory } from ${JSON.stringify(new URL("../durable.js", import.meta.url).href)};
      const harness = () => ({ open: async () => ({ prompt() { throw new Error("no turns"); }, resume() { throw new Error("no turns"); }, openTurn: null, settled: async () => {}, saveCheckpoint: async () => {}, exportCheckpoint: async () => new Uint8Array(), close: async () => {} }) });
      const durability = memory();
      const agent = createDurableAgentFactory({ harness: () => harness(), defaultDurability: async () => memory() })({ durability });
      await agent.newSessionId();
      await agent.close();
      await durability.create().queue.send({ type: "cancel", messageId: "late-delayed", sessionId: "closed", agent: "default" }, { delaySeconds: 60 });
    `;
    // Node kills a child still running after `timeout`, well before the delay ends.
    const child = spawn(process.execPath, ["--input-type=module", "-e", script], { stdio: "ignore", timeout: 10_000, killSignal: "SIGKILL" });
    const [code, signal] = await new Promise((resolve) => child.on("exit", (...exit) => resolve(exit)));
    assert.equal(signal, null, "the process exited on its own, without waiting for the delay");
    assert.equal(code, 0);
  });
}

test("a prompt's own signal still cancels its turn after its agent closed, though the session's cancel is refused", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const held = holdStep("upsilon-1");
  const controller = new AbortController();
  const running = session.prompt("upsilon", { messageId: "turn-upsilon", signal: controller.signal });
  await held.holding;
  // close() waits for the running turn, so it settles only after the abort.
  const closing = agent.close();
  try {
    await assert.rejects(session.cancel(), /agent is closed/);
    controller.abort();
    // The held step ends only on a cancel: a lost one holds the turn until
    // the runner's time limit fails the test.
    assert.equal((await running.result).stopReason, "cancelled", "the prompt's signal cancelled its turn after the close");
  } finally {
    held.release();
    await closing;
  }
});

test("a closed agent's wake handler rejects, and its handOff() and close() resolve", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  await textOf(agent.session().prompt("alpha"));
  const handler = agent.wakeHandler();
  await agent.close();
  await assert.rejects(handler(new Request("http://localhost/wake", { method: "POST", body: "{}" })), /agent is closed/);
  await assert.rejects(agent.wakeHandler()(new Request("http://localhost/wake", { method: "POST", body: "{}" })), /agent is closed/);
  await agent.handOff();
  await agent.close();
});

if (durabilityKind === "memory") {
  test("the docs of a closed agent name the message it throws, its wake handler, and its handOff()", async () => {
    const readme = await readFile(new URL("../README.md", import.meta.url), "utf8");
    const types = await readFile(new URL("../types/libfx.d.cts", import.meta.url), "utf8");
    const [rule] = /^- \*\*A closed agent takes no more calls\.\*\*.*$/m.exec(readme) ?? [""];
    const agentInterface = types.slice(types.indexOf("export interface FxAgent {"));
    const [, closeDoc] = /\/\*\*((?:(?!\*\/)[^])*)\*\/\s*close\(\): Promise<void>;/.exec(agentInterface) ?? [];
    for (const [name, doc] of [["README.md", rule], ["types/libfx.d.cts FxAgent.close()", closeDoc ?? ""]]) {
      const prose = doc.replace(/\n\s*\*?\s*/g, " ");
      assert.match(prose, /fx agent is closed/, `${name} names createFxAgent()'s own message`);
      assert.match(prose, /wakeHandler/, `${name} says what a closed agent's wake handler does`);
      assert.match(prose, /handOff/, `${name} says what a closed agent's handOff() does`);
    }
  });
}

test("a prompt withdrawn while it waits keeps the prompts behind it waiting for the ones before it", async () => {
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), { writeMs: 300 }));
  const session = agent.session();
  const first = session.prompt([imageOf(5)], { messageId: "turn-first" });
  const controller = new AbortController();
  const second = session.prompt([imageOf(6)], { messageId: "turn-second", signal: controller.signal });
  const third = session.prompt("third", { messageId: "turn-third" });
  await sleep(20);
  controller.abort();
  assert.equal((await second.result).stopReason, "cancelled");
  assert.equal((await first.result).stopReason, "end_turn");
  assert.equal((await third.result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["image", "third"], "the prompt behind the withdrawn one still came after the one before it");
  await agent.close();
});

test("an image prompt its first worker could not start runs from the log with the same base64, once", async () => {
  const { agent, seen } = recordingAgent(await durabilityFor(), { refuseFirst: true });
  const session = agent.session();
  const shot = { ...image, sourceRef: "uploads:shot" };
  assert.equal((await session.prompt([shot], { messageId: "turn-img" }).result).stopReason, "end_turn");
  assert.deepEqual(seen, [[shot], [shot]]);
  const again = await agent.session(session.id).prompt([shot], { messageId: "turn-img" }).result;
  assert.equal(again.repeated, true);
  assert.equal(seen.length, 2, "the retry ran nothing");
  await agent.close();
});

test("a prompt and a steer keep what their caller sent, however the caller changes it after the call", async () => {
  const { agent, seen } = recordingAgent(await durabilityFor());
  try {
    const session = agent.session();
    const block = { type: "text", text: "as sent" };
    const turn = session.prompt([block], { messageId: "turn-sent" });
    block.text = "changed";
    await turn.result;
    // A block whose text reads differently each time is read once.
    let reads = 0;
    const shifting = { type: "text", get text() { reads += 1; return reads === 1 ? "first read" : "later read"; } };
    await session.prompt([shifting], { messageId: "turn-getter" }).result;
    assert.deepEqual(seen, [[{ type: "text", text: "as sent" }], [{ type: "text", text: "first read" }]], "each turn ran what its caller sent");
    const steerBlock = { type: "text", text: "steer as sent" };
    const steering = session.steer([steerBlock], { messageId: "steer-sent" });
    steerBlock.text = "changed";
    await steering;
    const entries = await (await agent[Symbol.for("libfx.durableInternals")].openLog(session.id)).read();
    const inputOf = (id) => entries.find(({ entry }) => entry.k === "input" && entry.messageId === id)?.entry.input;
    assert.deepEqual(inputOf("turn-sent"), [{ type: "text", text: "as sent" }]);
    assert.deepEqual(inputOf("turn-getter"), [{ type: "text", text: "first read" }]);
    assert.deepEqual(inputOf("steer-sent"), [{ type: "text", text: "steer as sent" }], "the log holds the steer as sent");
  } finally {
    await agent.close();
  }
});

test("an image block is read once, so the log holds what was checked", async () => {
  const { agent, seen } = recordingAgent(await durabilityFor());
  const session = agent.session();
  // Accessors that answer one way when checked and another way after.
  let dataReads = 0;
  let mimeReads = 0;
  const shifting = {
    type: "image",
    get data() { dataReads += 1; return dataReads === 1 ? png : new Uint8Array([1, 2, 3]); },
    mimeType: "image/png",
    sourceRef: "uploads:shifting",
  };
  const relabelled = {
    type: "image",
    data: png,
    get mimeType() { mimeReads += 1; return mimeReads === 1 ? "image/png" : undefined; },
  };
  assert.equal((await session.prompt([{ type: "text", text: "look" }, shifting, relabelled]).result).stopReason, "end_turn");
  assert.deepEqual(seen.at(-1), [{ type: "text", text: "look" }, { ...image, sourceRef: "uploads:shifting" }, image]);
  assert.deepEqual([dataReads, mimeReads], [1, 1]);
  // An Array subclass whose map() returns something else still stores its blocks.
  class Remapped extends Array { map() { return "not the caller's blocks"; } }
  const blocks = Remapped.from([{ type: "text", text: "remapped" }, image]);
  assert.equal((await session.prompt(blocks).result).stopReason, "end_turn");
  assert.deepEqual(seen.at(-1), [{ type: "text", text: "remapped" }, image]);
  await agent.close();
});

const pngName = Buffer.from(await crypto.subtle.digest("SHA-256", pngBytes)).toString("hex");
// Every image stream's name holds this: "_user_", then the base64url of the
// namespace "libfx-image-".
const imageStreamTag = `_user_${Buffer.from("libfx-image-").toString("base64url")}`;

test("a prompt and a steer read each block once, toJSON included, so the log holds the image check's copy", async () => {
  const { agent, seen } = recordingAgent(await durabilityFor());
  try {
    const session = agent.session();
    const entries = async () => (await (await agent[Symbol.for("libfx.durableInternals")].openLog(session.id)).read()).map(({ entry }) => entry);
    const inputOf = async (id) => (await entries()).find((entry) => entry.k === "input" && entry.messageId === id)?.input;
    const named = { type: "image", mimeType: "image/png", data: { sha256: pngName } };
    // A block whose type reads `first`, then `later` on every read after.
    const shiftingType = (first, later, rest) => {
      const reads = { count: 0 };
      return { reads, block: { get type() { reads.count += 1; return reads.count === 1 ? first : later; }, ...rest } };
    };
    const promptRefusal = (error) => error instanceof TypeError && error.message === "a durable prompt carries image data as a base64 string";
    const steerRefusal = (error) => error instanceof TypeError && error.message === "a durable steer carries image data as a base64 string";

    const textFirst = shiftingType("text", "image", { text: "t", mimeType: "image/png", data: png });
    await session.prompt([textFirst.block], { messageId: "p-text-first" }).result;
    assert.equal(textFirst.reads.count, 1, "a prompt block's type is read once");
    assert.deepEqual(await inputOf("p-text-first"), [{ type: "text", text: "t", mimeType: "image/png", data: png }], "the log holds the text block that was checked");
    const imageFirst = shiftingType("image", "text", { mimeType: "image/png", data: png });
    await session.prompt([imageFirst.block], { messageId: "p-image-first" }).result;
    assert.equal(imageFirst.reads.count, 1);
    assert.deepEqual(await inputOf("p-image-first"), [named], "the image went to the image store");
    await session.prompt([{ type: "text", text: "t", toJSON: () => image }], { messageId: "p-to-json" }).result;
    assert.deepEqual(await inputOf("p-to-json"), [named], "an image a toJSON() returns goes to the image store");
    assert.deepEqual(seen.slice(-2), [[image], [image]]);
    // A toJSON() on a block's class is read as JSON reads it.
    class Note { constructor(words) { this.words = words; } toJSON() { return { type: "text", text: this.words }; } }
    await session.prompt([new Note("from a class")], { messageId: "p-class" }).result;
    assert.deepEqual(await inputOf("p-class"), [{ type: "text", text: "from a class" }]);
    assert.throws(() => session.prompt([{ ...image, toJSON: () => ({ ...image, data: 123 }) }]), promptRefusal);
    assert.throws(() => session.prompt([{ type: "text", text: "t", toJSON: () => ({ type: "image", mimeType: "image/png", data: 123 }) }]), promptRefusal);

    const steerImageFirst = shiftingType("image", "text", { mimeType: "image/png", data: 123 });
    await assert.rejects(session.steer([steerImageFirst.block]), steerRefusal);
    assert.equal(steerImageFirst.reads.count, 1, "a steer block's type is read once");
    const steerTextFirst = shiftingType("text", "image", { text: "s", mimeType: "image/png", data: 123 });
    await session.steer([steerTextFirst.block], { messageId: "s-text-first" });
    assert.equal(steerTextFirst.reads.count, 1);
    assert.deepEqual(await inputOf("s-text-first"), [{ type: "text", text: "s", mimeType: "image/png", data: 123 }]);
    await assert.rejects(session.steer([{ type: "text", text: "s", toJSON: () => ({ type: "image", mimeType: "image/png", data: 123 }) }]), steerRefusal);
    await assert.rejects(session.steer([{ type: "image", mimeType: "image/png", data: 123 }]), steerRefusal);
    await assert.rejects(session.steer([{ type: "image", mimeType: "image/png", data: new Uint8Array(pngBytes) }]), steerRefusal);
    await session.steer([{ type: "text", text: "s", toJSON: () => image }], { messageId: "s-to-json" });
    assert.deepEqual(await inputOf("s-to-json"), [named]);
    let textReads = 0;
    await session.steer([{ type: "text", get text() { textReads += 1; return textReads === 1 ? "first read" : "later read"; } }], { messageId: "s-getter" });
    assert.deepEqual(await inputOf("s-getter"), [{ type: "text", text: "first read" }]);

    // A resource block's own object is copied too.
    const resource = { type: "resource", resource: { uri: "file:///notes.md", text: "as sent" } };
    const turn = session.prompt([resource], { messageId: "p-resource" });
    resource.resource.text = "changed";
    await turn.result;
    const steerResource = { type: "resource", resource: { uri: "file:///notes.md", text: "steer as sent" } };
    const steering = session.steer([steerResource], { messageId: "s-resource" });
    steerResource.resource.text = "changed";
    await steering;
    assert.deepEqual(await inputOf("p-resource"), [{ type: "resource", resource: { uri: "file:///notes.md", text: "as sent" } }]);
    assert.deepEqual(await inputOf("s-resource"), [{ type: "resource", resource: { uri: "file:///notes.md", text: "steer as sent" } }]);

    const images = (await entries()).filter((entry) => entry.k === "input" && Array.isArray(entry.input)).flatMap((entry) => entry.input).filter((block) => block?.type === "image");
    assert.ok(images.every((block) => typeof block.data?.sha256 === "string"), "every image in the log is named, never base64 or other data");
  } finally {
    await agent.close();
  }
});

test("a prompt and a steer call each block's toJSON() once, as JSON.stringify does, and refuse image data JSON would drop", async () => {
  const { agent } = recordingAgent(await durabilityFor());
  try {
    const session = agent.session();
    const entries = async () => (await (await agent[Symbol.for("libfx.durableInternals")].openLog(session.id)).read()).map(({ entry }) => entry);
    const inputOf = async (id) => (await entries()).find((entry) => entry.k === "input" && entry.messageId === id)?.input;
    const named = { type: "image", mimeType: "image/png", data: { sha256: pngName } };
    const sends = {
      prompt: (input, messageId) => session.prompt(input, { messageId }).result,
      steer: (input, messageId) => session.steer(input, { messageId }),
    };
    for (const [kind, send] of Object.entries(sends)) {
      const refusal = (error) => error instanceof TypeError && error.message === `a durable ${kind} carries image data as a base64 string`;
      const refuses = async (input) => assert.rejects(async () => send(input), refusal);

      // A toJSON() that returns its own block is called once; JSON leaves
      // the function out of what it writes.
      let selfCalls = 0;
      const self = { ...image, toJSON() { selfCalls += 1; return selfCalls === 1 ? this : { type: "text", text: "second call" }; } };
      await send([self], `${kind}-self`);
      assert.equal(selfCalls, 1, "a toJSON() returning its block is called once");
      assert.deepEqual(await inputOf(`${kind}-self`), [named]);

      // The object a toJSON() returns is written as JSON writes it, so its
      // own toJSON() is never called.
      const nested = { type: "text", text: "t", toJSON: () => ({ type: "text", text: "outer", toJSON: () => image }) };
      await send([nested], `${kind}-nested`);
      assert.deepEqual(await inputOf(`${kind}-nested`), JSON.parse(JSON.stringify([nested])));
      assert.deepEqual(await inputOf(`${kind}-nested`), [{ type: "text", text: "outer" }]);

      // A toJSON getter is read once: a function a later read returns is
      // never called.
      let toJSONReads = 0;
      const shifting = { type: "text", text: "t", get toJSON() { toJSONReads += 1; return toJSONReads === 1 ? undefined : () => image; } };
      await send([shifting], `${kind}-to-json-getter`);
      assert.equal(toJSONReads, 1, "a toJSON getter is read once");
      assert.deepEqual(await inputOf(`${kind}-to-json-getter`), [{ type: "text", text: "t" }]);

      // A function block's toJSON() is called, as JSON calls it, and the
      // image it returns is checked.
      await refuses([Object.assign(() => {}, { toJSON: () => ({ type: "image", mimeType: "image/png", data: () => {} }) })]);
      // A type that JSON writes as "image" makes an image block, and data
      // that JSON would drop is refused, not left out.
      await refuses([{ type: { toJSON: () => "image" }, mimeType: "image/png", data: () => {} }]);
      await refuses([{ type: "image", mimeType: "image/png", data: Symbol("bytes") }]);
      await refuses([{ type: "image", mimeType: "image/png", data: { toJSON: () => undefined } }]);
    }
  } finally {
    await agent.close();
  }
});

test("a steer reads its input's length once, so the log holds the blocks that were checked", async () => {
  const { agent } = recordingAgent(await durabilityFor());
  try {
    const session = agent.session();
    // An array whose length reads `first`, then `later` on every read after.
    const shifting = (first, later) => {
      const reads = { count: 0 };
      const input = new Proxy([{ type: "text", text: "s" }], {
        get(target, key, receiver) {
          if (key !== "length") return Reflect.get(target, key, receiver);
          reads.count += 1;
          return reads.count === 1 ? first : later;
        },
      });
      return { reads, input };
    };
    const shrinking = shifting(1, 0);
    await session.steer(shrinking.input, { messageId: "s-shrinking" });
    assert.equal(shrinking.reads.count, 1, "the steer's length is read once");
    const entries = await (await agent[Symbol.for("libfx.durableInternals")].openLog(session.id)).read();
    const inputOf = (id) => entries.find(({ entry }) => entry.k === "input" && entry.messageId === id)?.entry.input;
    assert.deepEqual(inputOf("s-shrinking"), [{ type: "text", text: "s" }], "the log holds the block that was checked, not an empty steer");
    const growing = shifting(0, 1);
    await assert.rejects(session.steer(growing.input), /^TypeError: steer input must be a non-empty string or array of content blocks$/);
    assert.equal(growing.reads.count, 1);
  } finally {
    await agent.close();
  }
});

// The durability with a faulty image store: with `fault.lose`, every image
// reads back as missing; with `fault.corrupt`, every image reads back with
// its last byte changed; `fault.failWrites` fails that many image writes;
// `fault.writeMs` makes each image write wait that long first. The test may
// change `fault` as it goes. A World's faults are in its streams, under the
// code that names images.
function faultyImages(durability, fault = {}) {
  fault.failWrites ??= 0;
  const slowly = async () => { if (fault.writeMs) await sleep(fault.writeMs); };
  const refuse = () => {
    fault.failWrites -= 1;
    throw new Error("the store is full");
  };
  const flipped = (bytes) => {
    if (!(bytes instanceof Uint8Array) || bytes.byteLength === 0) return bytes;
    const copy = bytes.slice();
    copy[copy.length - 1] ^= 0xff;
    return copy;
  };
  if (typeof durability.create === "function") {
    return {
      ...durability,
      create() {
        const backend = durability.create();
        return {
          ...backend,
          async session(id) {
            const log = await backend.session(id);
            return {
              ...log,
              images: {
                put: async (name, bytes) => {
                  await slowly();
                  return fault.failWrites > 0 ? refuse() : log.images.put(name, bytes);
                },
                get: async (name) => {
                  if (fault.lose) return undefined;
                  const bytes = await log.images.get(name);
                  return fault.corrupt ? flipped(bytes) : bytes;
                },
              },
            };
          },
        };
      },
    };
  }
  const isImage = (name) => String(name).includes(imageStreamTag);
  const bound = (target, value) => (typeof value === "function" ? value.bind(target) : value);
  return {
    ...durability,
    async world() {
      const world = await durability.world();
      const streams = new Proxy(world.streams, {
        get(target, prop) {
          const value = Reflect.get(target, prop);
          if (prop === "write") {
            return async (runId, name, chunk) => {
              if (!isImage(name)) return value.call(target, runId, name, chunk);
              await slowly();
              return fault.failWrites > 0 ? refuse() : value.call(target, runId, name, chunk);
            };
          }
          if (prop === "getChunks") {
            return async (runId, name, options) => {
              if (fault.lose && isImage(name)) return { data: [], cursor: null, hasMore: false, done: false };
              const result = await value.call(target, runId, name, options);
              if (!fault.corrupt || !isImage(name) || !Array.isArray(result?.data)) return result;
              return { ...result, data: result.data.map((chunk) => ({ ...chunk, data: flipped(chunk?.data) })) };
            };
          }
          return bound(target, value);
        },
      });
      return new Proxy(world, { get: (target, prop) => (prop === "streams" ? streams : bound(target, Reflect.get(target, prop))) });
    },
  };
}

// Every file under a World's folder, for checking what it stored. A lock or
// temporary file gone by the time it is read is skipped.
async function filesUnder(dir) {
  const files = [];
  for (const entry of await readdir(dir, { withFileTypes: true, recursive: true })) {
    if (!entry.isFile()) continue;
    try {
      files.push(await readFile(join(entry.parentPath ?? entry.path, entry.name)));
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
    }
  }
  return files;
}

test("a durable prompt stores each image once in the session's image store, and the log only names it", async () => {
  const durability = await durabilityFor();
  const { agent, seen } = recordingAgent(durability);
  const session = agent.session();
  const turn = session.prompt([
    { type: "text", text: "look" },
    image,
    { ...image, sourceRef: "uploads:shot" },
    image,
  ]);
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.deepEqual(seen, [[{ type: "text", text: "look" }, image, { ...image, sourceRef: "uploads:shot" }, image]]);
  if (typeof durability.create === "function") {
    const log = await durability.create().session(session.id);
    const entries = (await log.readSince("0")).map(({ entry }) => entry);
    assert.deepEqual(entries.find((entry) => entry.k === "input")?.input, [
      { type: "text", text: "look" },
      { type: "image", mimeType: "image/png", data: { sha256: pngName } },
      { type: "image", mimeType: "image/png", sourceRef: "uploads:shot", data: { sha256: pngName } },
      { type: "image", mimeType: "image/png", data: { sha256: pngName } },
    ]);
    assert.ok(!JSON.stringify(entries).includes(png), "no entry holds the image's base64");
    assert.deepEqual(await log.images.get(pngName), pngBytes);
  }
  await agent.close();
  if (typeof durability.create !== "function") {
    // On disk: the image's bytes once, in its stream, and its base64 nowhere.
    const files = await filesUnder(dirs.at(-1));
    assert.ok(!files.some((bytes) => bytes.includes(Buffer.from(png))), "no file holds the image's base64");
    assert.equal(files.filter((bytes) => bytes.includes(Buffer.from(pngBytes))).length, 1, "one file holds the image's bytes");
  }
});

test("an image the session's store no longer holds fails its turn, naming it", async () => {
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), { lose: true }));
  const session = agent.session();
  const result = await session.prompt([{ type: "text", text: "look" }, image]).result;
  assert.equal(result.stopReason, "error");
  assert.match(result.error.message, new RegExp(`does not hold image ${pngName}`));
  assert.deepEqual(seen, [], "the harness never ran it");
  assert.equal((await session.prompt("after").result).stopReason, "end_turn");
  await agent.close();
});

test("an image whose stored bytes changed fails its turn, naming it", async () => {
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), { corrupt: true }));
  const session = agent.session();
  const result = await session.prompt([{ type: "text", text: "look" }, image]).result;
  assert.equal(result.stopReason, "error");
  // A World's read skips bytes that don't match the name, so to it the image
  // is missing; a store that returns them fails the check after the read.
  assert.match(result.error.message, new RegExp(`(holds other bytes under|does not hold) image ${pngName}`));
  assert.deepEqual(seen, [], "the harness never ran it");
  assert.equal((await session.prompt("after").result).stopReason, "end_turn");
  await agent.close();
});

test("a World whose streams lack getChunks refuses an image prompt before storing it, and text still runs", async () => {
  const durability = await durabilityFor();
  // memory() keeps images itself; the others keep them in World streams.
  if (typeof durability.world !== "function") return;
  const bound = (target, value) => (typeof value === "function" ? value.bind(target) : value);
  const withoutGetChunks = {
    ...durability,
    async world() {
      const world = await durability.world();
      const streams = new Proxy(world.streams, { get: (target, prop) => (prop === "getChunks" ? undefined : bound(target, Reflect.get(target, prop))) });
      return new Proxy(world, { get: (target, prop) => (prop === "streams" ? streams : bound(target, Reflect.get(target, prop))) });
    },
  };
  const { agent, seen } = recordingAgent(withoutGetChunks);
  const session = agent.session();
  const refused = session.prompt([{ type: "text", text: "look" }, image]);
  await assert.rejects(refused.accepted, (error) => error instanceof TypeError && /getChunks/.test(error.message));
  await assert.rejects(refused.result);
  assert.equal((await session.prompt("text only").result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["text only"]);
  await agent.close();
});

test("a failed image write rejects the prompt before anything is stored", async () => {
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), { failWrites: 1 }));
  const session = agent.session();
  const refused = session.prompt([{ type: "text", text: "look" }, image], { messageId: "refused-img" });
  // The store's own error.
  const storeFailed = (error) => error.message === "the store is full";
  await assert.rejects(refused.accepted, storeFailed);
  await assert.rejects(refused.result, storeFailed);
  assert.equal((await session.prompt([{ type: "text", text: "again" }, image]).result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["image"], "only the second prompt was stored and ran");
  // The refused prompt was never stored, so its retry is a new turn.
  const retried = await session.prompt([{ type: "text", text: "look" }, image], { messageId: "refused-img" }).result;
  assert.equal(retried.stopReason, "end_turn");
  assert.notEqual(retried.repeated, true);
  assert.deepEqual(kinds(seen), ["image", "image"]);
  await agent.close();
});

test("a failed image write rejects a steer before it is sent", async () => {
  const fault = {};
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), fault));
  const session = agent.session();
  assert.equal((await session.prompt("first").result).stopReason, "end_turn");
  fault.failWrites = 1;
  // The store's own error.
  await assert.rejects(session.steer([{ type: "text", text: "look" }, image]), (error) => error.message === "the store is full");
  // The steer was never sent, so no turn ran for it before the next prompt.
  assert.equal((await session.prompt("after").result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["first", "after"]);
  await agent.close();
});

if (durabilityKind === "memory") {
  const steerText = "keep it short";

  // An agent on memory() whose log reads a test can fail, and whose turns
  // record the steers they take, as fx's engine takes them. With
  // `faults.holdNext`, the next read waits for `faults.failHeld()` and then
  // fails; with `faults.failAll`, every read fails.
  const agentWithFailingReads = (steerId) => {
    const reads = [];
    const steers = [];
    const faults = { holdNext: false, failAll: false };
    const failing = new Promise((resolve) => { faults.failHeld = resolve; });
    const base = memory();
    // One backend for every agent on it, as memory() has.
    let wrapped = null;
    const durability = {
      ...base,
      create() {
        const backend = base.create();
        return wrapped ??= {
          ...backend,
          async session(id) {
            const log = await backend.session(id);
            return {
              ...log,
              async readSince(cursor) {
                const read = { failed: false, foundSteer: false };
                reads.push(read);
                if (faults.failAll) {
                  // Fails after a turn of the event loop, as I/O does, so a
                  // read loop that never stops still lets the test time out.
                  await new Promise((resolve) => setImmediate(resolve));
                  read.failed = true;
                  throw new Error("the log is unreachable");
                }
                if (faults.holdNext) {
                  faults.holdNext = false;
                  await failing;
                  read.failed = true;
                  throw new Error("the log is unreachable");
                }
                const entries = await log.readSince(cursor);
                read.foundSteer = entries.some(({ entry }) => entry.k === "input" && entry.messageId === steerId);
                return entries;
              },
            };
          },
        };
      },
    };
    const create = createDurableAgentFactory({
      harness: () => ({
        async open(args) {
          const engine = await scriptedHarness()().open(args);
          return {
            ...engine,
            prompt(input, options) {
              const turn = engine.prompt(input, options);
              return {
                ...turn,
                async steer(text, id) {
                  steers.push(text);
                  await args.store.append({ idempotencyKey: `steer:${id}`, data: encoder.encode("{}"), marks: [{ accepted: id }, { placed: id }] });
                },
              };
            },
          };
        },
      }),
      defaultDurability: async () => memory(),
    });
    return { agent: create({ durability }), backend: durability.create(), reads, steers, faults };
  };

  // The steer readers of the turns running for `session` in this process.
  const runningSteerReaders = (backend, session) => globalThis[Symbol.for("libfx.steerReaders")].unnamed.get(backend)?.get(session.id);

  test("a steer joins the running turn when the log read in flight as it is stored fails", async () => {
    const steerId = "steer-during-failed-read";
    const { agent, backend, reads, steers, faults } = agentWithFailingReads(steerId);
    const session = agent.session();
    const mark = prompted.length;
    const held = holdStep("steady-0");
    const turn = session.prompt("steady", { messageId: "steady" });
    const failAfterTurnReader = async () => { faults.failHeld(); };
    let readers;
    try {
      await held.holding;
      readers = runningSteerReaders(backend, session);
      assert.equal(readers?.size, 1, "the running turn has one steer reader");
      // A read through the turn's own reader ends every read in flight, so
      // the next read is the one the steer starts.
      const [turnReader] = readers;
      await turnReader();
      // steer() calls this right after the turn's reader, which has asked
      // for one more read by then; the read in flight then fails.
      readers.add(failAfterTurnReader);
      faults.holdNext = true;
      const readsBefore = reads.length;
      await session.steer(steerText, { messageId: steerId });
      assert.deepEqual(steers, [steerText], "the steer missed the running turn");
      const readsSinceSteer = reads.slice(readsBefore);
      assert.equal(readsSinceSteer[0]?.failed, true, "the read the steer started failed");
      assert.ok(readsSinceSteer.slice(1).some((read) => read.foundSteer), "a read after the failed one applied the steer");
      held.release();
      assert.equal((await turn.result).stopReason, "end_turn");
      await untilIdle(agent);
      assert.deepEqual(prompted.slice(mark), ["steady"], "the steer ran as no turn of its own");
    } finally {
      readers?.delete(failAfterTurnReader);
      held.release();
      await agent.close();
    }
  });

  test("a steer whose log reads all fail still resolves, and the next read that works gives it to the turn", async () => {
    const steerId = "steer-while-reads-fail";
    const { agent, backend, reads, steers, faults } = agentWithFailingReads(steerId);
    const session = agent.session();
    const mark = prompted.length;
    const held = holdStep("stalled-0");
    const turn = session.prompt("stalled", { messageId: "stalled" });
    try {
      await held.holding;
      const [turnReader] = runningSteerReaders(backend, session);
      await turnReader();
      faults.failAll = true;
      const readsBefore = reads.length;
      // A read loop that kept going after its reads failed would never let
      // steer() resolve.
      await session.steer(steerText, { messageId: steerId });
      const readsSinceSteer = reads.slice(readsBefore);
      assert.ok(readsSinceSteer.length > 0 && readsSinceSteer.every((read) => read.failed), "every read since the steer failed");
      assert.deepEqual(steers, [], "no read gave the turn the steer");
      faults.failAll = false;
      await turnReader();
      assert.deepEqual(steers, [steerText], "the steer stayed in the log for the next read");
      held.release();
      assert.equal((await turn.result).stopReason, "end_turn");
      await untilIdle(agent);
      assert.deepEqual(prompted.slice(mark), ["stalled"], "the steer ran as no turn of its own");
    } finally {
      held.release();
      await agent.close();
    }
  });

  test("a steer over 64 KiB ends the running turn and runs as its own turn, while 64 KiB still joins", async () => {
    const steers = [];
    let endedForSteer = 0;
    let steerErrors = 0;
    const held = holdStep("steer-limit-0");
    const create = createDurableAgentFactory({
      harness: () => ({
        async open(args) {
          const engine = await scriptedHarness()().open(args);
          return {
            ...engine,
            prompt(input, options) {
              const turn = engine.prompt(typeof input === "string" && input.length > 64 * 1024 ? "large-turn" : input, options);
              return {
                ...turn,
                steer(text, id) {
                  const bytes = encoder.encode(typeof text === "string" ? text : text.map((b) => b.text).join("\n")).byteLength;
                  if (bytes > 64 * 1024) {
                    steerErrors += 1;
                    throw new RangeError("steering text exceeds limit");
                  }
                  steers.push({ id, bytes });
                  return args.store.append({ idempotencyKey: `steer:${id}`, data: encoder.encode("{}"), marks: [{ accepted: id }, { placed: id }] });
                },
                endForSteer() {
                  endedForSteer += 1;
                  held.release();
                },
              };
            },
            get openTurn() { return engine.openTurn; },
          };
        },
      }),
      defaultDurability: async () => memory(),
    });
    const agent = create({ durability: memory() });
    const mark = prompted.length;
    try {
      const session = agent.session();
      const turn = session.prompt("steer-limit", { messageId: "t-base" });
      await held.holding;
      await session.steer("a".repeat(64 * 1024), { messageId: "s-exact" });
      assert.deepEqual(steers, [{ id: "s-exact", bytes: 64 * 1024 }], "an exact 64 KiB steer joins inline");
      assert.equal(endedForSteer, 0);
      await session.steer("x".repeat(70_000), { messageId: "s-large" });
      await new Promise((resolve) => setImmediate(resolve));
      assert.equal(steerErrors, 0, "the oversized steer never reached turn.steer()");
      assert.equal(endedForSteer, 1, "the oversized steer requested endForSteer()");
      assert.equal((await turn.result).stopReason, "end_turn");
      await untilIdle(agent);
      assert.deepEqual(prompted.slice(mark), ["t-base", "s-large"], "the oversized steer ran as its own turn");
      // Multi-byte UTF-8 and multi-block text exceeding 64 KiB UTF-8 bytes are also non-joinable.
      const folded = foldSessionLog([
        { cursor: "1", entry: { k: "input", key: "prompt:p1", type: "prompt", messageId: "p1", input: "hi" } },
        { cursor: "2", entry: { k: "record", data: "e30=", marks: [{ start: "p1" }] } },
        { cursor: "3", entry: { k: "input", key: "steer:s-mb", type: "steer", messageId: "s-mb", input: "é".repeat(32 * 1024 + 1) } },
        { cursor: "4", entry: { k: "input", key: "steer:s-blk", type: "steer", messageId: "s-blk", input: [{ type: "text", text: "a".repeat(40_000) }, { type: "text", text: "b".repeat(40_000) }] } },
      ]);
      assert.equal(folded.endOpen, true);
      assert.deepEqual(folded.steers, []);
      assert.deepEqual(folded.pending.map((item) => item.messageId), ["s-mb", "s-blk"]);
    } finally {
      held.release();
      await agent.close();
    }
  });

  test("queued oversized and empty-text steers on resume do not retry-loop", async () => {
    const durability = memory();
    let steerCalls = 0;
    let resumeCalls = 0;
    let endedForSteer = 0;
    const held = holdStep("resume-steer-0");
    const makeHarness = () => ({
      async open(args) {
        const engine = await scriptedHarness()().open(args);
        const wrap = (turn) => ({
          ...turn,
          steer(input, id) {
            steerCalls += 1;
            const text = typeof input === "string" ? input : Array.isArray(input) ? input.map((b) => b.text).join("\n") : "";
            if (text.length === 0 || encoder.encode(text).byteLength > 64 * 1024) throw new TypeError("non-joinable steer");
            return args.store.append({ idempotencyKey: `steer:${id}`, data: encoder.encode("{}"), marks: [{ accepted: id }, { placed: id }] });
          },
          endForSteer() { endedForSteer += 1; },
        });
        return {
          ...engine,
          prompt(input, options) {
            if (Array.isArray(input) && input.every((b) => b?.type === "text" && b.text === "")) {
              return scriptedTurn(async () => ({ stopReason: "error", error: { name: "TypeError", message: "prompt is empty" } }), () => {});
            }
            return wrap(engine.prompt(typeof input === "string" && input.length > 64 * 1024 ? "large-resumed" : input, options));
          },
          resume(options) {
            resumeCalls += 1;
            return wrap(engine.resume(options));
          },
          get openTurn() { return engine.openTurn; },
        };
      },
    });
    const first = createDurableAgentFactory({ harness: makeHarness, defaultDurability: async () => memory() })({ durability });
    const second = createDurableAgentFactory({ harness: makeHarness, defaultDurability: async () => memory() })({ durability });
    const session = first.session();
    try {
      const firstTurn = session.prompt("resume-steer", { messageId: "t-open" });
      void firstTurn.result.catch(() => {});
      await held.holding;
      const log = await first[Symbol.for("libfx.durableInternals")].openLog(session.id);
      await first.handOff({ within: 10 });
      await first.close();
      await log.append({ k: "input", key: "steer:pre-large", type: "steer", messageId: "pre-large", input: "x".repeat(70_000) });
      await log.append({ k: "input", key: "steer:pre-empty", type: "steer", messageId: "pre-empty", input: [{ type: "text", text: "" }] });
      held.release();
      const after = await second.session(session.id).prompt("after", { messageId: "t-after" }).result;
      assert.equal(after.stopReason, "end_turn");
      await untilIdle(second);
      assert.equal(steerCalls, 0, "neither oversized nor empty-text steer was handed to turn.steer()");
      assert.ok(endedForSteer >= 1, "endForSteer() was signalled for the queued non-joinable steer");
      assert.equal(resumeCalls, 1, "the open turn resumed once without retry-looping");
    } finally {
      held.release();
      await first.close().catch(() => {});
      await second.close().catch(() => {});
    }
  });

  test("a synchronous throw from turn.steer() does not escape drive() or skip a cancel in the same readOnce() batch", async () => {
    const base = memory();
    let wrapped = null;
    let gateRead = null;
    let releaseRead = null;
    let readAfterBatch = 0;
    let batchDelivered = false;
    let cancelledBeforeNextRead = false;
    const durability = {
      ...base,
      create() {
        const backend = base.create();
        return wrapped ??= {
          ...backend,
          async session(id) {
            const log = await backend.session(id);
            return {
              ...log,
              async readSince(cursor) {
                if (gateRead !== null) await gateRead;
                if (batchDelivered) readAfterBatch += 1;
                const entries = await log.readSince(cursor);
                if (entries.some(({ entry }) => entry?.type === "steer") && entries.some(({ entry }) => entry?.type === "cancel")) {
                  batchDelivered = true;
                }
                return entries;
              },
            };
          },
        };
      },
    };
    let steerCalls = 0;
    const held = holdStep("sync-throw-0");
    const create = createDurableAgentFactory({
      harness: () => ({
        async open(args) {
          const engine = await scriptedHarness()().open(args);
          const wrap = (turn) => ({
            ...turn,
            steer() {
              steerCalls += 1;
              throw new Error("sync steer boom");
            },
            cancel(options) {
              if (batchDelivered && readAfterBatch === 0) cancelledBeforeNextRead = true;
              return turn.cancel(options);
            },
          });
          return {
            ...engine,
            prompt: (input, options) => wrap(engine.prompt(input, options)),
            resume: (options) => wrap(engine.resume(options)),
            get openTurn() { return engine.openTurn; },
          };
        },
      }),
      defaultDurability: async () => memory(),
    });
    const agent = create({ durability });
    try {
      const session = agent.session();
      const turn = session.prompt("sync-throw", { messageId: "t-sync" });
      await held.holding;
      const log = await agent[Symbol.for("libfx.durableInternals")].openLog(session.id);
      const [turnReader] = runningSteerReaders(durability.create(), session);
      await turnReader();
      gateRead = new Promise((resolve) => { releaseRead = resolve; });
      await log.append({ k: "input", key: "steer:s-boom", type: "steer", messageId: "s-boom", input: "boom" });
      await log.append({ k: "input", key: "cancel:c-same", type: "cancel", messageId: "c-same" });
      const read = turnReader();
      releaseRead();
      gateRead = null;
      await read;
      await new Promise((resolve) => setImmediate(resolve));
      assert.equal(steerCalls, 1, "turn.steer() was invoked for the steer");
      assert.equal(batchDelivered, true, "steer and cancel landed in one readOnce() batch");
      assert.equal(cancelledBeforeNextRead, true, "cancel ran during the same readOnce() batch despite turn.steer() throwing");
      assert.equal((await turn.result).stopReason, "cancelled");

      // Also verify the state.steers startup path on resume does not escape drive().
      const s2 = agent.session();
      const held2 = holdStep("sync-resume-0");
      try {
        const first2 = s2.prompt("sync-resume", { messageId: "t-sync-2" });
        void first2.result.catch(() => {});
        await held2.holding;
        const log2 = await agent[Symbol.for("libfx.durableInternals")].openLog(s2.id);
        await agent.handOff({ within: 10 });
        await agent.close();
        await log2.append({ k: "input", key: "steer:s-resume-boom", type: "steer", messageId: "s-resume-boom", input: "boom" });
        held2.release();
        const agent2 = create({ durability });
        try {
          assert.equal((await agent2.session(s2.id).prompt("done", { messageId: "t-done-2" }).result).stopReason, "end_turn");
        } finally {
          await agent2.close();
        }
      } finally {
        held2.release();
      }
    } finally {
      releaseRead?.();
      held.release();
      await agent.close().catch(() => {});
    }
  });

  test("session.steer() calls checkPrompt() and rejects invalid or empty blocks before storing", async () => {
    const checked = [];
    const create = createDurableAgentFactory({
      harness: () => ({
        checkPrompt(input) {
          checked.push(input);
          if (Array.isArray(input)) {
            for (const block of input) {
              if (block?.type === "text" && typeof block.text !== "string") throw new TypeError("text block requires string");
            }
            if (!input.some((block) => block?.type === "image" || (block?.type === "text" && block.text.length > 0))) {
              throw new TypeError("prompt is empty");
            }
          }
        },
        open: (args) => scriptedHarness()().open(args),
      }),
      defaultDurability: async () => memory(),
    });
    const agent = create({ durability: memory() });
    try {
      const session = agent.session(await agent.newSessionId());
      const log = await agent[Symbol.for("libfx.durableInternals")].openLog(session.id);
      const countInputs = async () => (await log.read()).filter(({ entry }) => entry?.k === "input").length;
      await assert.rejects(session.steer([{ type: "text", text: "" }], { messageId: "bad-empty" }), /prompt is empty/);
      await assert.rejects(session.steer([{ type: "text", text: 123 }], { messageId: "bad-num" }), /text block requires string/);
      assert.equal(await countInputs(), 0, "rejected steers were not stored");
      assert.deepEqual(checked, [[{ type: "text", text: "" }], [{ type: "text", text: 123 }]]);
      await session.steer("valid steer", { messageId: "good-steer" });
      assert.equal(await countInputs(), 1, "accepted steer was stored");
      assert.equal(checked.at(-1), "valid steer");
    } finally {
      await agent.close();
    }
  });
}

test("a retried image prompt the log already holds is answered without writing its images again", async () => {
  const fault = {};
  const { agent, seen } = recordingAgent(faultyImages(await durabilityFor(), fault));
  const session = agent.session();
  assert.equal((await session.prompt([{ type: "text", text: "look" }, image], { messageId: "img-once" }).result).stopReason, "end_turn");
  // From now on every image write fails, so a retry that wrote again would fail.
  fault.failWrites = Infinity;
  const again = await agent.session(session.id).prompt([{ type: "text", text: "look" }, image], { messageId: "img-once" }).result;
  assert.equal(again.repeated, true);
  assert.equal(again.stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["image"], "the retry ran nothing");
  await agent.close();
});

test("base64 is the same with and without the runtime's own encoder and decoder", async () => {
  const reference = (bytes) => btoa(String.fromCharCode(...bytes));
  const inputs = [...Array.from({ length: 9 }, (_, n) => pngBytes.subarray(0, n + 1)), Uint8Array.from({ length: 3000 }, (_, i) => (i * 131) & 255)];
  const run = async () => {
    const { agent, seen } = recordingAgent(await durabilityFor());
    const session = agent.session();
    // Each image is decoded to be stored, and encoded again for the harness.
    for (const bytes of inputs) assert.equal((await session.prompt([{ type: "image", data: reference(bytes), mimeType: "image/png" }]).result).stopReason, "end_turn");
    // Each turn's records went through the log as base64 and back.
    const words = JSON.parse(decoder.decode(await session.checkpoint()));
    await agent.close();
    return { seen, words };
  };
  const native = await run();
  const encode = Uint8Array.prototype.toBase64;
  const decode = Uint8Array.fromBase64;
  delete Uint8Array.prototype.toBase64;
  delete Uint8Array.fromBase64;
  let fallback;
  try {
    fallback = await run();
  } finally {
    if (encode) Uint8Array.prototype.toBase64 = encode;
    if (decode) Uint8Array.fromBase64 = decode;
  }
  for (const result of [native, fallback]) {
    assert.deepEqual(result.seen.map((input) => input[0].data), inputs.map(reference));
    assert.equal(result.words.length, inputs.length * 3);
  }
});

test("a worker lives only while a delivery runs it", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const internals = agent[Symbol.for("libfx.durableInternals")];
  for (const name of ["pi", "rho", "sigma"]) await agent.session().prompt(name).result;
  for (let waited = 0; internals.liveWorkers() > 0 && waited < 2000; waited += 20) await sleep(20);
  assert.equal(internals.liveWorkers(), 0);
  await agent.close();
});

test("opening a new session opens no store and takes no id until the session is used", async () => {
  const base = await durabilityFor();
  const dir = durabilityKind === "memory" ? null : dirs.at(-1);
  const filesBefore = dir ? await readdir(dir) : [];
  let opened = 0;
  const counted = typeof base.create === "function"
    ? { ...base, create() { opened += 1; return base.create(); } }
    : { ...base, world() { opened += 1; return base.world(); } };
  const idle = createAgent({ durability: counted });
  idle.session();
  await idle.close();
  const agent = createAgent({ durability: counted });
  const session = agent.session();
  // An open that started anything has run its first steps by now: they
  // take only promise callbacks, which all run before the next task.
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(opened, 0, "opening a session opened no store");
  assert.equal(session.id, null);
  if (dir) assert.deepEqual(await readdir(dir), filesBefore, "opening a session wrote no file");
  const turn = session.prompt("alpha");
  const { sessionId } = await turn.accepted;
  assert.equal(session.id, sessionId);
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(opened, 1);
  await agent.close();
});

test("a new session's id can come before its first prompt, and null is no id", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  assert.throws(() => agent.session(null), /session id must be/);
  const id = await agent.newSessionId();
  const first = agent.session(id).prompt("alpha", { messageId: "turn-a" });
  assert.equal((await first.accepted).sessionId, id);
  assert.equal((await first.result).stopReason, "end_turn");
  // The same first request sent again reaches the same session and runs once.
  const again = await agent.session(id).prompt("alpha", { messageId: "turn-a" }).result;
  assert.equal(again.repeated, true);
  assert.deepEqual(JSON.parse(decoder.decode(await agent.session(id).checkpoint())), ["alpha-0", "alpha-1", "alpha-2"]);
  await agent.close();
});

// A memory durability whose stream loses each failed turn's end, as when
// that write fails after the log recorded the failure.
function losingFailedEnds(base) {
  let wrapped = null;
  const dropped = (line) => {
    try {
      const event = JSON.parse(line);
      return event.type === "turn_end" && event.stopReason === "error";
    } catch { return false; }
  };
  return {
    ...base,
    create() {
      const backend = base.create();
      wrapped ??= Object.assign(Object.create(backend), {
        async session(id) {
          const log = await backend.session(id);
          const ui = Object.assign(Object.create(log.ui), { write: (lines) => log.ui.write(lines.filter((line) => !dropped(line))) });
          return Object.assign(Object.create(log), { ui });
        },
      });
      return wrapped;
    },
  };
}

if (durabilityKind === "memory") {
  test("a retried prompt whose failed turn left no end on the stream answers with its error at once", async () => {
    const { agent, counts } = agentWhoseEnginesFailAfter(0, losingFailedEnds(memory()));
    const session = agent.session();
    // Its view never hears the end it lost; the log still has the failure.
    await session.prompt("alpha", { messageId: "turn-a" }).accepted;
    while (counts.opens === 0) await new Promise((wait) => setTimeout(wait, 10));
    await new Promise((wait) => setTimeout(wait, landMs));
    let timer;
    const result = await Promise.race([
      session.prompt("alpha", { messageId: "turn-a" }).result,
      new Promise((_resolve, reject) => { timer = setTimeout(() => reject(new Error("the retry waited for an end that never comes")), 5000); }),
    ]).finally(() => clearTimeout(timer));
    assert.equal(result.stopReason, "error");
    assert.equal(result.error.message, "no engine");
    assert.equal(result.repeated, true, "the failure is the earlier send's turn, so the retry reports a repeat");
    await agent.close();
  });
}

test("world() checks its options, and an agent names it among the durabilities", async () => {
  assert.throws(() => world(), /world\(\) takes a World or a function that creates one/);
  assert.throws(() => world({}, { pollMs: 0 }), /world\(\) pollMs must be a positive integer/);
  assert.throws(() => world({}, { leaseMs: 999 }), /world\(\) leaseMs must be an integer of at least 1000/);
  assert.throws(() => world({}, { leaseMs: 1500.5 }), /world\(\) leaseMs must be an integer of at least 1000/);
  assert.throws(() => world({}, { name: "pg", queueDurable: "yes" }), /pg\(\) queueDurable must be a boolean/);
  assert.throws(() => world({}, { name: "pg", queueLeases: 1 }), /pg\(\) queueLeases must be a boolean/);
  assert.throws(() => world({}, { name: "pg", livenessKnown: true }), /pg\(\) livenessKnown needs alive\(\)/);
  assert.throws(() => world({}, { alive: true }), /world\(\) alive must be a function/);
  assert.throws(() => world({}, { name: "pg", runInRequest: true }), /pg\(\) runInRequest needs queueLeases/);
  assert.throws(() => world({}, { waitUntil: true }), /world\(\) waitUntil must be a function/);
  assert.deepEqual([world({}).runInRequest, world({}, { queueLeases: true }).runInRequest, world({}, { queueLeases: true, runInRequest: false }).runInRequest], [false, true, false]);
  // vercel() runs prompts in the request unless its leases are renewed.
  const { vercel } = await import("../durable/vercel.mjs");
  assert.deepEqual([vercel().runInRequest, vercel({ leaseMs: 15_000 }).runInRequest], [true, false]);
  assert.equal(typeof vercel().waitUntil, "function");
  assert.throws(() => createAgent({ durability: {} }), /durability must come from memory\(\), local\(\), vercel\(\) or world\(\)/);
});

if (durabilityKind === "world") {
  test("an app's World stays the app's: libfx neither starts nor closes it", async () => {
    const durability = await durabilityFor();
    const instance = await durability.world();
    const calls = [];
    for (const key of ["start", "close"]) {
      const original = instance[key];
      instance[key] = async (...args) => { calls.push(key); return original.apply(instance, args); };
    }
    const agent = createAgent({ durability });
    assert.equal((await agent.session().prompt("alpha", { messageId: "turn-a" }).result).stopReason, "end_turn");
    await agent.close();
    assert.deepEqual(calls, []);
    const next = createAgent({ durability });
    assert.equal((await next.session().prompt("beta", { messageId: "turn-b" }).result).stopReason, "end_turn", "the World still serves the next agent");
    await next.close();
  });

  test("agents given one World take its deliveries in turn, and one closing leaves the others theirs", async () => {
    const durability = await durabilityFor();
    const first = createAgent({ durability });
    const second = createAgent({ durability });
    assert.equal((await first.session().prompt("one", { messageId: "turn-1" }).result).stopReason, "end_turn");
    assert.equal((await second.session().prompt("two", { messageId: "turn-2" }).result).stopReason, "end_turn");
    // The World's one handler for libfx's queue came last from the second.
    await second.close();
    assert.equal((await first.session().prompt("three", { messageId: "turn-3" }).result).stopReason, "end_turn");
    await first.close();
  });

  // An app that shares its World with the Workflow SDK restarts, and the
  // World recovers its runs as it starts: a run that recorded no queue
  // namespace goes to the Workflow SDK's queue, which fails a run whose
  // workflow it lacks (`tests/tla/sdk/QueueRecovery.tla` LibfxRunsNotFailed).
  // A recovery message carries no prompt, so libfx acks it at once, whatever
  // its agents are named (RecoveryAckedFirstTime).
  for (const name of ["default", "ops"]) {
    test(`a World that recovers its runs at startup hands ${name === "default" ? "an agent with no name" : "a named agent"} its session back, acks it once, and the session goes on`, async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-core-recovery-"));
      dirs.push(dir);
      const named = name === "default" ? {} : { name };
      const before = createAgent({ durability: await durabilityAt(dir), ...named });
      const session = before.session();
      assert.equal((await session.prompt("alpha", { messageId: "turn-a" }).result).stopReason, "end_turn");
      await before.close();
      const restarted = await restartedWorldAt(dir);
      try {
        const after = createAgent({ durability: restarted.durability, ...named });
        // It takes the World's deliveries before the World starts.
        await after.newSessionId();
        await restarted.start();
        const ofSession = () => restarted.deliveries.filter((delivery) => delivery.runId === session.id);
        for (let waited = 0; ofSession().length === 0 && waited < 5000; waited += 20) await sleep(20);
        assert.deepEqual(await restarted.run(session.id), { status: "running", namespace: "libfx" }, "the session's run is not failed");
        // world-local delivers a refused message again 5 s later.
        assert.deepEqual(ofSession().map(({ consumer, attempt, status }) => ({ consumer, attempt, status })), [{ consumer: "libfx", attempt: 1, status: 200 }], "libfx's route took the session's run and acked it");
        const { text, result } = await textOf(after.session(session.id).prompt("beta", { messageId: "turn-b" }));
        assert.equal(result.stopReason, "end_turn");
        assert.equal(text, "beta-0 beta-1 beta-2");
        assert.deepEqual(JSON.parse(decoder.decode(await after.session(session.id).checkpoint())), ["alpha-0", "alpha-1", "alpha-2", "beta-0", "beta-1", "beta-2"]);
        await after.close();
      } finally {
        await restarted.close();
      }
    });
  }

  // The same for a World that delivers over HTTP, to the route the app
  // mounts: Workflow's Postgres World recovers its runs too.
  test("a route acks a recovery message, which carries no prompt, at once, whatever its agents are named", async () => {
    const { createWorld } = await import(new URL("../durable/node_modules/@workflow/world-local/dist/index.js", import.meta.url).href);
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-recovery-route-"));
    dirs.push(dir);
    const stored = createWorld({ dataDir: dir, recoverActiveRuns: false });
    await stored.start();
    const instance = {
      ...stored,
      registerHandler: undefined,
      queue: async () => ({ messageId: "msg_route" }),
      createQueueHandler: (_prefix, handler) => async (request) => {
        try {
          await handler(await request.json(), { queueName: "__libfx_wkf_workflow_libfx/session", messageId: "msg_recovery", attempt: 1 });
          return new Response("ok");
        } catch (error) {
          return Response.json({ code: error?.code }, { status: 500 });
        }
      },
    };
    const ops = createAgent({ durability: world(instance, { name: "route", queueDurable: true }), name: "ops" });
    try {
      await ops.newSessionId();
      const response = await ops.wakeHandler()(new Request("https://app.example/wake", { method: "POST", body: JSON.stringify({ runId: await ops.newSessionId() }) }));
      assert.equal(response.status, 200, `the route acked the message: ${await response.clone().text()}`);
    } finally {
      await ops.close();
      await stored.close();
    }
  });
}

test("a prompt's signal lets its turn go once the turn ends in this process, though nobody reads it", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  const controller = new AbortController();
  for (let index = 0; index < 5; index += 1) await session.prompt(`unread${index}`, { signal: controller.signal }).accepted;
  // The session runs its turns in order, so the unread ones ended first.
  assert.equal((await session.prompt("read").result).stopReason, "end_turn");
  assert.equal(getEventListeners(controller.signal, "abort").length, 0, "no turn holds the signal");
  await agent.close();
});

test("a turn's end in one store never lets go of a prompt's signal in another store", async () => {
  // A World's store is its `store`, or else its name, which this run's
  // queue Worlds share; an app gives each customer a store of its own.
  const storeNamed = (store) => (durabilityKind === "queue" ? { store } : {});
  const theirs = createAgent({ durability: await durabilityFor(storeNamed("theirs")) });
  const ours = createAgent({ durability: await durabilityFor(storeNamed("ours")) });
  const held = holdStep("ours-1");
  try {
    // The same session id and message id in two stores that share nothing.
    const id = await ours.newSessionId();
    const controller = new AbortController();
    const turn = ours.session(id).prompt("ours", { messageId: "m-same", signal: controller.signal });
    await held.holding;
    const other = theirs.session(id);
    assert.equal((await other.prompt("theirs", { messageId: "m-same" }).result).stopReason, "end_turn");
    // That worker heard its first turn end before it ran this one.
    assert.equal((await other.prompt("theirs again").result).stopReason, "end_turn");
    assert.equal(getEventListeners(controller.signal, "abort").length, 1, "the other store's turn left our signal alone");
    controller.abort();
    assert.equal((await turn.result).stopReason, "cancelled");
  } finally {
    held.release();
    await theirs.close();
    await ours.close();
  }
});

// An AbortSignal whose `letGo` resolves once nothing listens for its abort.
function watchedSignal() {
  const controller = new AbortController();
  const { signal } = controller;
  let letGoNow;
  const letGo = new Promise((resolve) => { letGoNow = resolve; });
  const remove = signal.removeEventListener.bind(signal);
  signal.removeEventListener = (...args) => {
    remove(...args);
    if (getEventListeners(signal, "abort").length === 0) letGoNow();
  };
  return { controller, signal, letGo };
}

// An AbortSignal whose removeEventListener throws; `removing` resolves at its
// first call, and `abort()` aborts the signal.
function brokenSignal() {
  const signal = Object.assign(new EventTarget(), { aborted: false });
  let removingNow;
  const removing = new Promise((resolve) => { removingNow = resolve; });
  signal.removeEventListener = () => {
    removingNow();
    throw new Error("the signal broke");
  };
  const abort = () => {
    signal.aborted = true;
    signal.dispatchEvent(new Event("abort"));
  };
  return { signal, removing, abort };
}

// Whether a prompt in this process waits to hear that turn `messageId` of
// session `sessionId` on `durability`'s store ended. A memory() store is its
// backend, which memory() makes once.
function waitsForTurnEnd(durability, sessionId, messageId) {
  const registry = globalThis[Symbol.for("libfx.turnEndWatchers")];
  const key = JSON.stringify([sessionId, messageId]);
  const stores = durabilityKind === "memory" ? [registry.unnamed.get(durability.create())] : [...registry.named.values()];
  return stores.some((entries) => entries?.has(key) === true);
}

// A memory() durability whose backend a test can change, with each session
// log it opens passed through `wrap`.
function changedMemory(wrap = (log) => log) {
  const durability = memory();
  const backend = durability.create();
  const sessionOf = backend.session.bind(backend);
  backend.session = async (id) => wrap(await sessionOf(id));
  return { durability, backend };
}

test("a prompt's signal must remove listeners too, as an AbortSignal does", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  assert.throws(() => agent.session().prompt("alpha", { signal: { aborted: false, addEventListener() {} } }), { name: "TypeError", message: "prompt signal must be an AbortSignal" });
  await agent.close();
});

test("a signal whose removeEventListener throws stops no worker, and the other prompts of its turn still let theirs go", async () => {
  const errors = [];
  const agent = createAgent({ durability: await durabilityFor(), onEvent: (event) => { if (event.type === "session.error" || event.type === "ui.error") errors.push(event); } });
  const session = agent.session();
  const held = holdStep("kappa-1");
  try {
    const { signal: broken } = brokenSignal();
    await session.prompt("kappa", { messageId: "turn-k", signal: broken }).accepted;
    await held.holding;
    // The same turn, retried with a signal that works.
    const controller = new AbortController();
    await session.prompt("kappa", { messageId: "turn-k", signal: controller.signal }).accepted;
    held.release();
    assert.equal((await session.prompt("lambda").result).stopReason, "end_turn", "the session goes on");
    assert.equal(getEventListeners(controller.signal, "abort").length, 0, "the working signal was let go");
    assert.deepEqual(errors, []);
  } finally {
    held.release();
    await agent.close();
  }
});

test("a signal whose removeEventListener throws still cancels its running turn, and its prompt waits for nothing after", async () => {
  const durability = await durabilityFor();
  const agent = createAgent({ durability });
  const held = holdStep("brokenabort-1");
  try {
    const id = await agent.newSessionId();
    const broken = brokenSignal();
    const turn = agent.session(id).prompt("brokenabort", { messageId: "turn-ba", signal: broken.signal });
    await held.holding;
    assert.equal(waitsForTurnEnd(durability, id, "turn-ba"), true, "the running turn's prompt waits for its end");
    broken.abort();
    assert.equal(waitsForTurnEnd(durability, id, "turn-ba"), false, "the aborted prompt waits for nothing");
    assert.equal((await turn.result).stopReason, "cancelled");
  } finally {
    held.release();
    await agent.close();
  }
});

test("an image prompt whose signal's removeEventListener throws is stored and runs", async () => {
  const { agent, seen } = recordingAgent(await durabilityFor());
  const turn = agent.session().prompt([{ type: "text", text: "look" }, imageOf(41)], { signal: brokenSignal().signal });
  await turn.accepted;
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.deepEqual(kinds(seen), ["image"]);
  await agent.close();
});

test("a retried prompt whose turn already ended lets its signal go, though nobody reads it", async () => {
  const agent = createAgent({ durability: await durabilityFor() });
  const session = agent.session();
  assert.equal((await session.prompt("mu", { messageId: "turn-m" }).result).stopReason, "end_turn");
  const { signal, letGo } = watchedSignal();
  await session.prompt("mu", { messageId: "turn-m", signal }).accepted;
  // The ended turn lets the signal go without anyone reading it.
  await letGo;
  await agent.close();
});

if (durabilityKind === "memory") {
  test("a prompt whose send fails lets its signal go, and its abort sends no cancel", async () => {
    const { durability, backend } = changedMemory();
    const agent = createAgent({ durability });
    const sent = [];
    backend.queue.send = async (message) => {
      sent.push(message);
      throw new Error("the queue is down");
    };
    const { controller, signal, letGo } = watchedSignal();
    const turn = agent.session().prompt("nu", { signal });
    await assert.rejects(turn.accepted, /the queue is down/);
    await letGo;
    controller.abort();
    assert.equal(sent.length, 1, "the abort sent nothing");
    await agent.close();
  });

  test("a prompt whose send fails waits for nothing after, though its signal's removeEventListener throws", async () => {
    const { durability, backend } = changedMemory();
    const agent = createAgent({ durability });
    backend.queue.send = async () => { throw new Error("the queue is down"); };
    const id = await agent.newSessionId();
    const broken = brokenSignal();
    const turn = agent.session(id).prompt("omicron", { messageId: "turn-o", signal: broken.signal });
    await assert.rejects(turn.accepted, /the queue is down/);
    await broken.removing;
    assert.equal(waitsForTurnEnd(durability, id, "turn-o"), false, "the failed prompt waits for no turn's end");
    await agent.close();
  });

  // A memory() agent whose queue records the type of each message sent to it
  // in `sent`, and fails the sends whose index `failing` returns true for.
  function queueRecordingAgent(failing = () => false) {
    const { durability, backend } = changedMemory();
    const queueSend = backend.queue.send.bind(backend.queue);
    const sent = [];
    backend.queue.send = async (message, ...rest) => {
      sent.push(message.type);
      if (failing(sent.length - 1)) throw new Error("the queue is down");
      return queueSend(message, ...rest);
    };
    return { agent: createAgent({ durability }), sent };
  }

  // The signals a prompt may take, each as `{ signal, abort }`.
  const abortables = [
    ["a plain signal", () => {
      const controller = new AbortController();
      return { signal: controller.signal, abort: () => controller.abort() };
    }],
    ["a signal whose removeEventListener throws", brokenSignal],
  ];

  for (const [name, abortable] of abortables) {
    // Each signal aborts in the caller's first step after the prompt is done,
    // as a `catch` or `finally` that cleans up does.
    test(`a prompt whose send failed sends no cancel when ${name} aborts at once after, and its retry runs`, async () => {
      const { agent, sent } = queueRecordingAgent((index) => index === 0);
      const session = agent.session(await agent.newSessionId());
      const { signal, abort } = abortable();
      try {
        await session.prompt("omicron", { messageId: "turn-o", signal }).accepted;
        assert.fail("the prompt was accepted");
      } catch (error) {
        abort();
        assert.match(error.message, /the queue is down/);
      }
      assert.equal((await session.prompt("omicron", { messageId: "turn-o" }).result).stopReason, "end_turn");
      assert.deepEqual(sent, ["prompt", "prompt"]);
      await agent.close();
    });

    test(`a finished prompt sends no cancel when ${name} aborts at once after`, async () => {
      const { agent, sent } = queueRecordingAgent();
      const session = agent.session();
      const { signal, abort } = abortable();
      const result = await session.prompt("pi", { signal }).result;
      abort();
      assert.equal(result.stopReason, "end_turn");
      // A cancel the abort sent would reach the queue before this prompt does.
      assert.equal((await session.prompt("rho").result).stopReason, "end_turn");
      assert.deepEqual(sent, ["prompt", "prompt"]);
      await agent.close();
    });

    test(`a prompt whose events were all read sends no cancel when ${name} aborts at once after`, async () => {
      const { agent, sent } = queueRecordingAgent();
      const session = agent.session();
      const { signal, abort } = abortable();
      const events = [];
      for await (const event of session.prompt("sigma", { signal })) events.push(event.type);
      abort();
      assert.notEqual(events.length, 0, "the turn's events were read");
      assert.equal((await session.prompt("tau").result).stopReason, "end_turn");
      assert.deepEqual(sent, ["prompt", "prompt"]);
      await agent.close();
    });
  }

  test("a turn whose end line fails to reach the stream still lets its prompt's signal go", async () => {
    const { durability } = changedMemory((log) => ({
      ...log,
      ui: {
        ...log.ui,
        async write(lines) {
          if (lines.some((line) => line.includes('"type":"turn_end"') && line.includes('"messageId":"turn-x"'))) throw new Error("the stream is down");
          return log.ui.write(lines);
        },
      },
    }));
    const uiErrors = [];
    const agent = createAgent({ durability, onEvent: (event) => { if (event.type === "ui.error") uiErrors.push(event); } });
    const session = agent.session();
    const controller = new AbortController();
    await session.prompt("xi", { messageId: "turn-x", signal: controller.signal }).accepted;
    // The session runs its turns in order, so the unread one ended first.
    assert.equal((await session.prompt("pi").result).stopReason, "end_turn");
    assert.equal(uiErrors.length, 1, "the end line's write failed");
    assert.equal(getEventListeners(controller.signal, "abort").length, 0, "the ended turn holds no signal");
    await agent.close();
  });

  test("a steer on one memory() never waits for a turn running on another memory() with the same session id", async () => {
    const reads = { count: 0 };
    const ours = createAgent({ durability: changedMemory((log) => ({ ...log, readSince: (cursor) => { reads.count += 1; return log.readSince(cursor); } })).durability });
    const theirs = createAgent({ durability: memory() });
    const held = holdStep("rho-1");
    try {
      const id = await ours.newSessionId();
      const turn = ours.session(id).prompt("rho");
      await held.holding;
      const before = reads.count;
      await theirs.session(id).steer("sigma");
      assert.equal(reads.count, before, "the other store's steer read nothing of ours");
      held.release();
      assert.equal((await turn.result).stopReason, "end_turn");
    } finally {
      held.release();
      await theirs.close();
      await ours.close();
    }
  });
}

if (durabilityKind !== "memory") {
  test("a store whose prompt signals were all let go keeps no entry for them", async () => {
    const stores = () => new Set(globalThis[Symbol.for("libfx.turnEndWatchers")]?.named.keys() ?? []);
    const before = stores();
    const added = () => [...stores()].filter((store) => !before.has(store));
    const agent = createAgent({ durability: await durabilityFor() });
    const session = agent.session();
    const held = holdStep("tau-1");
    try {
      // A turn its worker here ended, which nobody read.
      await session.prompt("upsilon", { signal: new AbortController().signal }).accepted;
      assert.equal((await session.prompt("phi").result).stopReason, "end_turn");
      assert.deepEqual(added(), [], "a turn's end left no entry");
      // A turn its prompt's signal cancelled.
      const controller = new AbortController();
      const turn = session.prompt("tau", { signal: controller.signal });
      await held.holding;
      controller.abort();
      assert.equal((await turn.result).stopReason, "cancelled");
      assert.deepEqual(added(), [], "an abort left no entry");
    } finally {
      held.release();
      await agent.close();
    }
  });
}

if (durabilityKind === "memory") {
  // Appends a rival lease continuing the current chain head and marks it live
  // so no retry reclaims the session during the test.
  async function rivalTakeOver(log, holder = "wkr-rival") {
    const state = foldSessionLog(await log.read());
    globalThis[Symbol.for("libfx.liveHolders")].add(holder);
    await log.append({ k: "lease", a: state.head, holder, epoch: state.lastEpoch + 1, expiresAt: Date.now() + 60_000 });
  }

  test("a replaced worker whose turn finishes without a fenced write emits no ended or turn_end", async () => {
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const viaRenewal of [false, true]) {
      const rival = `wkr-rival-end-${viaRenewal}`;
      const appended = [];
      const uiLines = [];
      let rawLog = null;
      const { durability, backend } = changedMemory((log) => {
        rawLog = log;
        return {
          ...log,
          async append(entry) {
            appended.push(entry);
            return log.append(entry);
          },
          ui: {
            ...log.ui,
            async write(lines) {
              for (const line of lines) {
                try { uiLines.push(JSON.parse(line)); } catch {}
              }
              return log.ui.write(lines);
            },
          },
        };
      });
      if (viaRenewal) {
        backend.livenessKnown = false;
        backend.leaseMs = 15;
      }
      let turnStarted;
      const started = new Promise((resolve) => { turnStarted = resolve; });
      let finishTurn;
      const done = new Promise((resolve) => { finishTurn = resolve; });
      let claimReady;
      const create = createDurableAgentFactory({
        harness: () => ({
          open: async ({ ready }) => {
            claimReady = ready;
            return {
              prompt: () => scriptedTurn(async (_push, signal) => {
                turnStarted();
                await Promise.race([done, new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }))]);
                return { stopReason: "cancelled" };
              }, () => {}),
              resume: () => null,
              openTurn: null,
              settled: async () => {},
              saveCheckpoint: async () => {},
              exportCheckpoint: async () => new Uint8Array(),
              close: async () => {},
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      let fencedNow;
      const fenced = new Promise((resolve) => { fencedNow = resolve; });
      const agent = create({ durability, onEvent: (event) => { if (event.type === "session.fenced") fencedNow(); } });
      try {
        const messageId = `turn-fenced-${viaRenewal}`;
        await agent.session().prompt("alpha", { messageId }).accepted;
        await started;
        assert.equal(await claimReady, true, "the first worker claimed the session");
        await rivalTakeOver(rawLog, rival);
        if (!viaRenewal) finishTurn();
        await Promise.race([fenced, sleep(5000).then(() => { throw new Error(`timed out waiting for session.fenced (viaRenewal=${viaRenewal})`); })]);
        assert.deepEqual(appended.filter((entry) => entry.k === "ended" && entry.messageId === messageId), [], `no ended entry written (viaRenewal=${viaRenewal})`);
        assert.deepEqual(uiLines.filter((line) => line.type === "turn_end" && line.messageId === messageId), [], `no turn_end emitted (viaRenewal=${viaRenewal})`);
      } finally {
        finishTurn?.();
        holders.delete(rival);
        await agent.close();
      }
    }
  });

  test("a stale log.read() after a failed lease renewal emits no ended, turn_end, or stopped", async () => {
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const kind of ["normal", "stopped"]) {
      const rival = `wkr-rival-stale-read-${kind}`;
      const appended = [];
      const uiLines = [];
      let rawLog = null;
      let armDefer = false;
      let deferred = false;
      let readEntered;
      const onReadEntered = new Promise((resolve) => { readEntered = resolve; });
      let releaseRead;
      const onReleaseRead = new Promise((resolve) => { releaseRead = resolve; });
      let renewalFailed;
      const onRenewalFailed = new Promise((resolve) => { renewalFailed = resolve; });
      const { durability, backend } = changedMemory((log) => {
        rawLog = log;
        return {
          ...log,
          async read() {
            if (armDefer && !deferred) {
              deferred = true;
              const staleSnapshot = await log.read();
              readEntered();
              await onReleaseRead;
              return staleSnapshot;
            }
            return log.read();
          },
          async append(entry) {
            appended.push(entry);
            try {
              return await log.append(entry);
            } catch (error) {
              if (entry.k === "lease" && deferred) renewalFailed();
              throw error;
            }
          },
          ui: {
            ...log.ui,
            async write(lines) {
              for (const line of lines) {
                try { uiLines.push(JSON.parse(line)); } catch {}
              }
              return log.ui.write(lines);
            },
          },
        };
      });
      backend.livenessKnown = false;
      backend.leaseMs = 15;
      let turnStarted;
      const started = new Promise((resolve) => { turnStarted = resolve; });
      let finishTurn;
      const done = new Promise((resolve) => { finishTurn = resolve; });
      let claimReady;
      const create = createDurableAgentFactory({
        harness: () => ({
          open: async ({ ready }) => {
            claimReady = ready;
            return {
              prompt: () => scriptedTurn(async () => {
                turnStarted();
                await done;
                if (kind === "stopped") throw harnessStopped("engine stopped");
                return { stopReason: "end_turn" };
              }, () => {}),
              resume: () => null,
              openTurn: null,
              settled: async () => {},
              saveCheckpoint: async () => {},
              exportCheckpoint: async () => new Uint8Array(),
              close: async () => {},
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      let fencedNow;
      const fenced = new Promise((resolve) => { fencedNow = resolve; });
      const agent = create({ durability, onEvent: (event) => { if (event.type === "session.fenced") fencedNow(); } });
      try {
        const messageId = `turn-stale-read-${kind}`;
        await agent.session().prompt("alpha", { messageId }).accepted;
        await started;
        assert.equal(await claimReady, true, `worker claimed the session (${kind})`);
        armDefer = true;
        finishTurn();
        await Promise.race([onReadEntered, sleep(5000).then(() => { throw new Error(`timed out waiting for log.read() (${kind})`); })]);
        await rivalTakeOver(rawLog, rival);
        await Promise.race([onRenewalFailed, sleep(5000).then(() => { throw new Error(`timed out waiting for lease renewal failure (${kind})`); })]);
        await sleep(0);
        releaseRead();
        await Promise.race([fenced, sleep(5000).then(() => { throw new Error(`timed out waiting for session.fenced (${kind})`); })]);
        assert.deepEqual(appended.filter((entry) => entry.k === "ended" && entry.messageId === messageId), [], `no ended entry written (${kind})`);
        assert.deepEqual(appended.filter((entry) => entry.k === "stopped" && entry.messageId === messageId), [], `no stopped entry written (${kind})`);
        assert.deepEqual(uiLines.filter((line) => line.type === "turn_end" && line.messageId === messageId), [], `no turn_end emitted (${kind})`);
      } finally {
        finishTurn?.();
        releaseRead?.();
        holders.delete(rival);
        await agent.close();
      }
    }
  });

  test("a replaced worker stops on skipped pending prompts instead of running the next prompt", async () => {
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const kind of ["cancelled", "stopped-out", "missing-image"]) {
      const rival = `wkr-rival-skip-${kind}`;
      const appended = [];
      const uiLines = [];
      const ranPrompts = [];
      let rawLog = null;
      const { durability, backend } = changedMemory((log) => {
        rawLog = log;
        return {
          ...log,
          async append(entry) {
            appended.push(entry);
            return log.append(entry);
          },
          ui: {
            ...log.ui,
            async write(lines) {
              for (const line of lines) {
                try { uiLines.push(JSON.parse(line)); } catch {}
              }
              return log.ui.write(lines);
            },
          },
        };
      });
      const create = createDurableAgentFactory({
        harness: () => ({
          open: async ({ ready }) => {
            await ready;
            await rivalTakeOver(rawLog, rival);
            return {
              prompt: (_input, { turnId }) => {
                ranPrompts.push(turnId);
                return scriptedTurn(async () => ({ stopReason: "end_turn" }), () => {});
              },
              resume: () => null,
              openTurn: null,
              settled: async () => {},
              saveCheckpoint: async () => {},
              exportCheckpoint: async () => new Uint8Array(),
              close: async () => {},
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      let fencedNow;
      const fenced = new Promise((resolve) => { fencedNow = resolve; });
      const agent = create({ durability, onEvent: (event) => { if (event.type === "session.fenced") fencedNow(); } });
      try {
        const id = await agent.newSessionId();
        const log = await backend.session(id);
        const input = kind === "missing-image" ? [{ type: "image", data: { sha256: "missing-image-sha" } }] : "first";
        await log.append({ k: "input", key: "prompt:p1", type: "prompt", messageId: "p1", input });
        if (kind === "cancelled") {
          await log.append({ k: "input", key: "cancel:c1", type: "cancel", messageId: "c1", target: "p1" });
        } else if (kind === "stopped-out") {
          for (let i = 0; i < 3; i += 1) await log.append({ k: "stopped", messageId: "p1" });
        }
        await log.append({ k: "input", key: "prompt:p2", type: "prompt", messageId: "p2", input: "second" });
        appended.length = 0;
        await agent.session(id).resume().accepted;
        await Promise.race([fenced, sleep(5000).then(() => { throw new Error(`timed out waiting for session.fenced (${kind})`); })]);
        assert.deepEqual(ranPrompts, [], `p2 did not run after ${kind} under a lost lease`);
        assert.deepEqual(appended.filter((entry) => entry.k === "ended" && entry.messageId === "p1"), [], `no ended entry written for ${kind}`);
        assert.deepEqual(uiLines.filter((line) => line.type === "turn_end" && line.messageId === "p1"), [], `no turn_end emitted for ${kind}`);
      } finally {
        holders.delete(rival);
        await agent.close();
      }
    }
  });

  test("closing a failed open turn keeps held steers, stays quiet, and does not end the next turn early", async () => {
    for (const { withCancel, withSteer } of [
      { withCancel: false, withSteer: true },
      { withCancel: true, withSteer: true },
      { withCancel: false, withSteer: false },
    ]) {
      const tag = `cancel=${withCancel},steer=${withSteer}`;
      const uiLines = [];
      const marks = [];
      const resumed = [];
      const routedSteers = [];
      let rawLog = null;
      const { durability } = changedMemory((log) => {
        rawLog = log;
        return {
          ...log,
          async append(entry) {
            const cursor = await log.append(entry);
            if (entry.k === "record" && entry.marks?.length) marks.push(...entry.marks);
            return cursor;
          },
          ui: {
            ...log.ui,
            async write(lines) {
              for (const line of lines) {
                try { uiLines.push(JSON.parse(line)); } catch {}
              }
              return log.ui.write(lines);
            },
          },
        };
      });
      let p2YieldedOnce = false;
      let key = 0;
      const create = createDurableAgentFactory({
        harness: () => ({
          open: async ({ store }) => {
            const loaded = await store.load();
            let openId = null;
            for (const record of loaded.journal) {
              const parsed = JSON.parse(decoder.decode(record.data));
              if (parsed.start) openId = parsed.turnId;
              if (parsed.end) openId = null;
            }
            const write = (data, m) => store.append({ idempotencyKey: `k:${key++}`, data: encoder.encode(JSON.stringify(data)), marks: m });
            return {
              get openTurn() { return openId ? { id: openId } : null; },
              resume: (opts) => {
                const targetId = openId;
                resumed.push({ id: targetId, cancelled: opts?.cancelled === true });
                const turn = scriptedTurn(async (push) => {
                  if (opts?.cancelled) {
                    push({ type: "text_delta", delta: "must-stay-hidden" });
                    if (withSteer) await write({ turnId: targetId, withdrawn: "s1" }, [{ withdrawn: "s1" }]);
                    await write({ turnId: targetId, end: true }, [{ end: true }]);
                    openId = null;
                    return { stopReason: "cancelled" };
                  }
                  await write({ turnId: targetId, end: true }, [{ end: true }]);
                  openId = null;
                  return { stopReason: "end_turn" };
                }, () => {});
                turn.steer = async (input, id) => { if (targetId === "p1") routedSteers.push({ input, id }); };
                return turn;
              },
              prompt: (_input, { turnId }) => scriptedTurn(async () => {
                // Simulate a harness that closes an unclosed prior turn when
                // prompt() runs directly over it (without withdrawing s1).
                if (openId) {
                  await write({ turnId: openId, end: true }, [{ end: true }]);
                  openId = null;
                }
                await write({ turnId, start: true }, [{ start: turnId }]);
                if (turnId === "p2" && !p2YieldedOnce) {
                  p2YieldedOnce = true;
                  await write({ turnId, yield: true }, [{ yield: true }]);
                  return { stopReason: "yielded" };
                }
                await write({ turnId, end: true }, [{ end: true }]);
                return { stopReason: "end_turn" };
              }, () => {}),
              settled: async () => {},
              saveCheckpoint: async () => {},
              exportCheckpoint: async () => new Uint8Array(),
              close: async () => {},
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      const agent = create({ durability });
      try {
        const id = await agent.newSessionId();
        const log = await agent[Symbol.for("libfx.durableInternals")].openLog(id);
        let head = await log.append({ k: "lease", a: null, holder: "wkr-old", epoch: 1, expiresAt: Date.now() - 1000 });
        await log.append({ k: "input", key: "prompt:p1", type: "prompt", messageId: "p1", input: "first" });
        head = await log.append({ k: "record", a: head, key: "r1", data: Buffer.from(JSON.stringify({ turnId: "p1", start: true })).toString("base64"), marks: [{ start: "p1" }] });
        if (withSteer) {
          await log.append({ k: "input", key: "steer:s1", type: "steer", messageId: "s1", input: "held-steer" });
          head = await log.append({ k: "record", a: head, key: "r2", data: Buffer.from(JSON.stringify({ turnId: "p1", accepted: "s1" })).toString("base64"), marks: [{ accepted: "s1" }] });
        }
        await log.append({ k: "release", a: head, holder: "wkr-old" });
        await log.append({ k: "failed", messageId: "p1", error: { name: "Error", message: "no engine" } });
        await log.ui.write([JSON.stringify({ type: "turn_end", messageId: "p1", stopReason: "error", usage: {}, error: { name: "Error", message: "no engine" }, epoch: 1 })]);
        if (withCancel) {
          await log.append({ k: "input", key: "cancel:c1", type: "cancel", messageId: "c1", target: "p1" });
        }
        marks.length = 0;
        uiLines.length = 0;
        const result = await agent.session(id).prompt("second", { messageId: "p2" }).result;
        assert.equal(result.stopReason, "end_turn", `p2 finished cleanly (${tag})`);
        assert.deepEqual(resumed.filter((call) => call.id === "p1"), [{ id: "p1", cancelled: true }], `p1 closed once as cancelled (${tag})`);
        assert.deepEqual(resumed.filter((call) => call.id === "p2"), [{ id: "p2", cancelled: false }], `p2 resumed after yield (${tag})`);
        assert.deepEqual(routedSteers, [], `no steers routed to closing p1 (${tag})`);
        assert.deepEqual(uiLines.filter((line) => line.messageId === "p1"), [], `no UI lines emitted while closing p1 (${tag})`);
        if (withSteer) {
          assert.ok(marks.some((mark) => mark.withdrawn === "s1"), `s1 was withdrawn (${tag})`);
          assert.deepEqual(uiLines.filter((line) => line.type === "turn_end" && line.messageId === "s1").map((line) => line.stopReason), ["end_turn"], `s1 ran as its own turn (${tag})`);
        }
        assert.deepEqual(uiLines.filter((line) => line.type === "turn_yield" && line.messageId === "p2").length, 1, `p2 yielded once without early turn_end (${tag})`);
        assert.deepEqual(uiLines.filter((line) => line.type === "turn_end" && line.messageId === "p2").map((line) => line.stopReason), ["end_turn"], `p2 ended only once (${tag})`);
        assert.equal(foldSessionLog(await rawLog.read()).openTurn, null, `no turn left open (${tag})`);
      } finally {
        await agent.close();
      }
    }
  });

  test("endTurn re-reads the log after ui.settle even without a chained end record", async () => {
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const mode of ["rival", "rival-with-p2", "new-prompt"]) {
      const rival = `wkr-rival-settle-${mode}`;
      let rawLog = null;
      let heldUi = false;
      let uiReleased = false;
      let readsAfterUi = 0;
      let opens = 0;
      let uiEntered;
      const onUiEntered = new Promise((resolve) => { uiEntered = resolve; });
      let releaseUi;
      const onReleaseUi = new Promise((resolve) => { releaseUi = resolve; });
      const { durability } = changedMemory((log) => {
        rawLog = log;
        return {
          ...log,
          async read() {
            const entries = await log.read();
            if (uiReleased) readsAfterUi += 1;
            return entries;
          },
          ui: {
            ...log.ui,
            async write(lines) {
              const parsed = lines.map((line) => JSON.parse(line));
              if (!heldUi && parsed.some((line) => line.type === "turn_end" && line.messageId === "p1")) {
                heldUi = true;
                uiEntered();
                await onReleaseUi;
                uiReleased = true;
                // Keep the line off the stream in rival modes so only tellEnded
                // could drop the prompt's abort listener.
                if (mode.startsWith("rival")) return;
              }
              return log.ui.write(lines);
            },
          },
        };
      });
      const ranPrompts = [];
      const create = createDurableAgentFactory({
        harness: () => ({
          open: async () => {
            opens += 1;
            return {
              prompt: (_input, { turnId }) => {
                ranPrompts.push(turnId);
                return scriptedTurn(async () => ({ stopReason: "error", error: { name: "Error", message: "refused" } }), () => {});
              },
              resume: () => null,
              openTurn: null,
              settled: async () => {},
              saveCheckpoint: async () => {},
              exportCheckpoint: async () => new Uint8Array(),
              close: async () => {},
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      let fencedNow;
      const fenced = new Promise((resolve) => { fencedNow = resolve; });
      const agent = create({ durability, onEvent: (event) => { if (event.type === "session.fenced") fencedNow(); } });
      try {
        const controller = new AbortController();
        if (mode === "rival-with-p2") {
          const id = await agent.newSessionId();
          const log = await agent[Symbol.for("libfx.durableInternals")].openLog(id);
          await log.append({ k: "input", key: "prompt:p1", type: "prompt", messageId: "p1", input: "first" });
          await log.append({ k: "input", key: "cancel:c1", type: "cancel", messageId: "c1", target: "p1" });
          await log.append({ k: "input", key: "prompt:p2", type: "prompt", messageId: "p2", input: "second" });
          await agent.session(id).resume().accepted;
        } else {
          const turn = agent.session().prompt("refuse", { messageId: "p1", signal: controller.signal });
          turn.result.catch(() => {});
        }
        await Promise.race([onUiEntered, sleep(5000).then(() => { throw new Error(`timed out waiting for ui.write (${mode})`); })]);
        if (mode.startsWith("rival")) {
          if (mode === "rival") assert.equal(getEventListeners(controller.signal, "abort").length, 1);
          await rivalTakeOver(rawLog, rival);
          releaseUi();
          await Promise.race([fenced, sleep(5000).then(() => { throw new Error(`timed out waiting for session.fenced (${mode})`); })]);
          assert.ok(readsAfterUi >= 1, `re-read log after ui.settle (${mode})`);
          if (mode === "rival") {
            assert.equal(getEventListeners(controller.signal, "abort").length, 1, "did not drop abort listener after losing lease during ui.settle");
          } else {
            assert.deepEqual(ranPrompts, [], "did not start p2 after losing lease during ui.settle");
          }
        } else {
          await rawLog.append({ k: "input", key: "prompt:p2", type: "prompt", messageId: "p2", input: "second" });
          releaseUi();
          const deadline = Date.now() + 5000;
          while (!ranPrompts.includes("p2") && Date.now() < deadline) await sleep(10);
          assert.deepEqual(ranPrompts, ["p1", "p2"], "ran p2 arriving during ui.settle");
          assert.equal(opens, 1, "saw p2 without releasing and reopening the harness");
        }
      } finally {
        releaseUi?.();
        holders.delete(rival);
        await agent.close();
      }
    }
  });

  test("endTurn still emits turn_end after an end record lands even if the lease later fails", async () => {
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const kind of ["mark-end-transient", "mark-end-fenced", "ended-then-rival"]) {
      const rival = `wkr-rival-after-end-${kind}`;
      const uiLines = [];
      let rawLog = null;
      let failRenew = false;
      let endSeen = false;
      let endLanded;
      const onEndLanded = new Promise((resolve) => { endLanded = resolve; });
      let renewFailed;
      const onRenewFailed = new Promise((resolve) => { renewFailed = resolve; });
      let settledEntered;
      const onSettledEntered = new Promise((resolve) => { settledEntered = resolve; });
      let releaseSettled;
      const onReleaseSettled = new Promise((resolve) => { releaseSettled = resolve; });
      const { durability, backend } = changedMemory((log) => {
        rawLog = log;
        return {
          ...log,
          async append(entry) {
            if (entry.k === "lease" && failRenew) {
              failRenew = false;
              setTimeout(() => renewFailed(), 0);
              throw new Error("transient lease error");
            }
            try {
              const cursor = await log.append(entry);
              if (entry.k === "record" && entry.marks?.some((mark) => mark.end === true)) {
                endSeen = true;
                endLanded();
              }
              if (kind === "ended-then-rival" && entry.k === "ended" && entry.messageId === "p1") {
                await rivalTakeOver(log, rival);
              }
              return cursor;
            } catch (error) {
              if (entry.k === "lease" && endSeen) renewFailed();
              throw error;
            }
          },
          ui: {
            ...log.ui,
            async write(lines) {
              for (const line of lines) {
                try { uiLines.push(JSON.parse(line)); } catch {}
              }
              return log.ui.write(lines);
            },
          },
        };
      });
      if (kind.startsWith("mark-end-")) {
        backend.livenessKnown = false;
        backend.leaseMs = 15;
      }
      const create = createDurableAgentFactory({
        harness: () => ({
          open: async ({ store }) => ({
            prompt: (_input, { turnId }) => scriptedTurn(async () => {
              if (kind.startsWith("mark-end-")) {
                await store.append({ idempotencyKey: `s:${turnId}`, data: encoder.encode("{}"), marks: [{ start: turnId }] });
                await store.append({ idempotencyKey: `e:${turnId}`, data: encoder.encode("{}"), marks: [{ end: true }] });
                return { stopReason: "end_turn" };
              }
              return { stopReason: "error", error: { name: "Error", message: "refused" } };
            }, () => {}),
            resume: () => null,
            openTurn: null,
            settled: async () => {
              if (kind.startsWith("mark-end-")) {
                settledEntered();
                await onReleaseSettled;
              }
            },
            saveCheckpoint: async () => {},
            exportCheckpoint: async () => new Uint8Array(),
            close: async () => {},
          }),
        }),
        defaultDurability: async () => memory(),
      });
      let fencedNow;
      const fenced = new Promise((resolve) => { fencedNow = resolve; });
      const agent = create({ durability, onEvent: (event) => { if (event.type === "session.fenced") fencedNow(); } });
      try {
        const turn = agent.session().prompt(kind === "ended-then-rival" ? "refuse" : "alpha", { messageId: "p1" });
        turn.result.catch(() => {});
        if (kind.startsWith("mark-end-")) {
          await Promise.all([onSettledEntered, onEndLanded]);
          if (kind === "mark-end-transient") failRenew = true;
          else await rivalTakeOver(rawLog, rival);
          await Promise.race([onRenewFailed, sleep(5000).then(() => { throw new Error(`timed out waiting for renewal failure (${kind})`); })]);
          await sleep(0);
          releaseSettled();
        }
        if (kind !== "mark-end-transient") {
          await Promise.race([fenced, sleep(5000).then(() => { throw new Error(`timed out waiting for session.fenced (${kind})`); })]);
        } else {
          const deadline = Date.now() + 5000;
          while (!uiLines.some((line) => line.type === "turn_end" && line.messageId === "p1") && Date.now() < deadline) {
            if (agent[Symbol.for("libfx.durableInternals")].liveWorkers() === 0) break;
            await sleep(10);
          }
          await sleep(50);
        }
        assert.equal(uiLines.filter((line) => line.type === "turn_end" && line.messageId === "p1").length, 1, `turn_end emitted once after end record landed (${kind})`);
      } finally {
        releaseSettled?.();
        holders.delete(rival);
        await agent.close();
      }
    }
  });
}

if (durabilityKind === "world" || durabilityKind === "queue") {
  test("a replaced worker that ends a turn its successor still runs leaves the prompt's signal able to cancel it", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-replaced-end-"));
    dirs.push(dir);
    const { durability, broker } = await queueWorldAt(dir, durabilityKind === "queue" ? { queueLeases: true, maxDurationMs: 600_000 } : { leaseMs: 60_000, maxDurationMs: 600_000 });
    let fencedNow;
    const fenced = new Promise((resolve) => { fencedNow = resolve; });
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.fenced") fencedNow(); } });
    const second = createAgent({ durability });
    // Both take deliveries from the World, the first one first.
    await first.newSessionId();
    await second.newSessionId();
    const replaced = holdStep("chi-1");
    const successor = holdStep("chi-2");
    try {
      const controller = new AbortController();
      const turn = first.session().prompt("chi", { messageId: "turn-chi", signal: controller.signal });
      await replaced.holding;
      // The queue gives up on the first worker's process and delivers the
      // prompt's message again; the second worker continues the turn and
      // holds its last step.
      const holders = globalThis[Symbol.for("libfx.liveHolders")];
      for (const holder of [...holders]) holders.delete(holder);
      holds.delete("chi-1");
      const [message] = broker.held((input) => input.messageId === "turn-chi");
      assert.ok(message, "the prompt's message is still held");
      broker.lapse(message);
      await successor.holding;
      // The first worker's step goes on: its write is refused, and it ends
      // the turn under its older lease.
      replaced.release();
      await fenced;
      assert.equal(getEventListeners(controller.signal, "abort").length, 1, "the turn still running holds its signal");
      controller.abort();
      assert.equal((await turn.result).stopReason, "cancelled");
    } finally {
      replaced.release();
      successor.release();
      await first.close();
      await second.close();
    }
  });
}

// A World durability whose session stream reads are counted.
function countingStreamReads(durability) {
  const counts = { reads: 0 };
  const worldOf = durability.world;
  const bound = (target, key) => {
    const value = Reflect.get(target, key);
    return typeof value === "function" ? value.bind(target) : value;
  };
  return [{
    ...durability,
    async world() {
      const world = await worldOf();
      const streams = new Proxy(world.streams, {
        get(target, key) {
          if (key !== "get") return bound(target, key);
          return (...args) => {
            counts.reads += 1;
            return target.get(...args);
          };
        },
      });
      return new Proxy(world, { get: (target, key) => (key === "streams" ? streams : bound(target, key)) });
    },
  }, counts];
}

if (durabilityKind !== "memory") {
  test("a prompt nobody reads holds no read of the session stream, and a later reader still sees its turn", async () => {
    const [durability, counts] = countingStreamReads(await durabilityFor());
    const agent = createAgent({ durability });
    const turn = agent.session().prompt("alpha", { messageId: "turn-a" });
    const { sessionId } = await turn.accepted;
    // The turn runs to its end with nobody reading it.
    let words = [];
    for (let waited = 0; words.length < 3 && waited < 5000; waited += 20) {
      await sleep(20);
      words = JSON.parse(decoder.decode(await agent.session(sessionId).checkpoint()));
    }
    assert.deepEqual(words, ["alpha-0", "alpha-1", "alpha-2"]);
    assert.equal(counts.reads, 0, "nothing read the session stream");
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "alpha-0 alpha-1 alpha-2", "a reader that comes later sees the whole turn");
    assert.ok(counts.reads > 0, "reading the view read the stream");
    await agent.close();
  });

  test("a prompt's signal holds no read of the session stream, and its abort still cancels a turn nobody reads", async () => {
    const [durability, counts] = countingStreamReads(await durabilityFor());
    const agent = createAgent({ durability });
    const session = agent.session();
    const unused = holdStep("alpha-1");
    const aborted = holdStep("beta-1");
    try {
      const first = session.prompt("alpha", { messageId: "turn-a", signal: new AbortController().signal });
      await unused.holding;
      assert.equal(counts.reads, 0, "a running turn whose signal never aborts read nothing");
      unused.release();
      const controller = new AbortController();
      const second = session.prompt("beta", { messageId: "turn-b", signal: controller.signal });
      await aborted.holding;
      assert.equal(counts.reads, 0, "nothing read the session stream");
      // The held step ends only when the turn is cancelled.
      controller.abort();
      assert.equal((await second.result).stopReason, "cancelled");
      assert.equal((await first.result).stopReason, "end_turn");
    } finally {
      unused.release();
      aborted.release();
      await agent.close();
    }
  });
}

// Runs one burst turn on `durability`, with the chunk write of each word in
// `slowWords` taking `delayMs` more, and returns what a reader open from the
// start, the turn's own events, a reader that came after, and a reconnect
// from the middle of the stream saw, and each write libfx made to the World.
async function runBurst({ durability, waves, gapMs = 0, slowWords = [], delayMs = 400 }) {
  const markers = slowWords.map((index) => `"delta":"${burstWord(index)} "`);
  const slow = slowChunkWrites((text) => (markers.some((marker) => text.includes(marker)) ? delayMs : 0));
  const writes = [];
  const createBurstAgent = createDurableAgentFactory({ harness: burstHarness({ waves, gapMs }), defaultDurability: async () => memory(), name: "createBurstAgent" });
  const agent = createBurstAgent({ durability: watchStreamWrites(durability, (event) => writes.push(event)) });
  try {
    const session = agent.session();
    const turn = session.prompt("go", { messageId: "turn-burst" });
    const count = waves.reduce((sum, words) => sum + words, 0) + 2;
    const live = readLines(session.stream(0), count, 3000);
    const events = [];
    for await (const event of turn) if (event.type === "text_delta") events.push(event.delta);
    await turn.result;
    const liveLines = await live;
    slow.restore();
    const replay = await readLines(session.stream(0), count, 3000);
    const cursor = replay[Math.floor(replay.length / 2)].cursor;
    const reconnect = await readLines(session.stream(cursor), count, 1000);
    return { events, liveLines, replay, cursor, reconnect, writes, delayed: slow.delayed };
  } finally {
    slow.restore();
    await agent.close();
  }
}

const deltasOf = (lines) => lines.filter((line) => line.type === "text_delta").map((line) => line.delta);
const burstWords = (count) => Array.from({ length: count }, (_, index) => `${burstWord(index)} `);

if (durabilityKind === "local") {
  // world-local 5.1.1 writes a batch's chunk files in parallel, and a live
  // reader shows any chunk file it finds, so a chunk that lands late shows
  // after the ones behind it. local() writes its UI lines one at a time.
  for (const [name, plan] of [
    ["the first chunk of a batch lands late", { waves: [12], slowWords: [1] }],
    ["a chunk in the middle of a batch lands late", { waves: [12], slowWords: [6] }],
    ["the last chunk of a batch lands late", { waves: [12], slowWords: [11] }],
    ["the first and a middle chunk of a batch land late", { waves: [12], slowWords: [1, 6] }],
    ["a batch of two lands with its first chunk late", { waves: [3], slowWords: [1] }],
    ["the one line of a turn lands late", { waves: [1], slowWords: [0] }],
    ["the first batch is slow and a second wave of lines comes while it is written", { waves: [4, 4], gapMs: 100, slowWords: [1] }],
  ]) {
    test(`local() shows a turn's lines in order when ${name}`, async () => {
      const ran = await runBurst({ durability: await durabilityFor(), ...plan });
      const words = burstWords(plan.waves.reduce((sum, count) => sum + count, 0));
      assert.equal(ran.delayed.length, plan.slowWords.length, "every slow write was applied once");
      assert.deepEqual(deltasOf(ran.liveLines), words, "a reader that was open from the start shows the words in order");
      assert.deepEqual(ran.events, words, "the turn's own events show the words in order");
      assert.deepEqual(deltasOf(ran.replay), words, "a reader that came after shows them in order");
      assert.deepEqual(ran.reconnect, ran.replay.filter((line) => line.cursor > ran.cursor), "a reconnect from the middle shows the lines after its cursor");
      assert.deepEqual(ran.liveLines.map((line) => line.type), ran.replay.map((line) => line.type), "the live reader and the later one see the same lines");
      assert.ok(ran.writes.filter((write) => write.op === "issue").every((write) => write.chunks.length === 1), "libfx gives local() one chunk per call");
    });
  }
}

if (durabilityKind === "world" || durabilityKind === "queue") {
  test("a World that is not local() gets a batch of lines in one writeMulti call", async () => {
    const ran = await runBurst({ durability: await durabilityFor(), waves: [12] });
    assert.deepEqual([...deltasOf(ran.replay)].sort(), burstWords(12), "every word is in the stream");
    const batches = ran.writes.filter((write) => write.op === "issue" && write.call === "writeMulti");
    assert.ok(batches.length > 0 && batches.every((write) => write.chunks.length > 1), JSON.stringify(ran.writes));
  });
}

// The fx.log entries a session's log holds, oldest first.
async function logEntries(durability, sessionId) {
  const instance = await durability.world();
  const page = await instance.events.list({ runId: sessionId, pagination: { sortOrder: "asc", limit: 1000 }, resolveData: "all" });
  return page.data
    .filter((event) => event.eventType === "step_created" && event.eventData?.stepName === "fx.log")
    .map((event) => JSON.parse(decoder.decode(event.eventData.input)));
}

if (durabilityKind === "world" || durabilityKind === "queue") {
  for (const [how, name] of [
    ["lapse", "a later delivery of the message whose delivery holds a session takes the session over at once"],
    // Vercel runs a delivery whose function's process exited again, attempt and all.
    ["rerun", "a delivery run again after its process died takes its session over at once"],
  ]) test(name, async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-redelivered-"));
    dirs.push(dir);
    // A lease that outlasts the test, renewed or held to a deadline ten
    // minutes away: only the redelivery can free the session.
    const { durability, broker } = await queueWorldAt(dir, durabilityKind === "queue" ? { queueLeases: true, maxDurationMs: 600_000 } : { leaseMs: 60_000, maxDurationMs: 600_000 });
    const fenced = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.fenced") fenced.push(event); } });
    const second = createAgent({ durability });
    // Both take deliveries from the World, the first one first.
    await first.newSessionId();
    await second.newSessionId();
    const held = holdStep("zeta-1");
    const before = ran.length;
    const session = first.session();
    const turn = session.prompt("zeta", { messageId: "turn-z" });
    await held.holding;
    // The queue gives up on the first worker's process, which this one no
    // longer runs as, and delivers the prompt's message again.
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const holder of [...holders]) holders.delete(holder);
    holds.delete("zeta-1");
    const [message] = broker.held((input) => input.messageId === "turn-z");
    assert.ok(message, "the prompt's message is still held");
    const lapsed = Date.now();
    broker[how](message);
    const { text, result } = await textOf(turn);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "zeta-0 zeta-1 zeta-2");
    assert.ok(Date.now() - lapsed < 5000, `the session was taken over ${Date.now() - lapsed} ms after its message came back, not when its lease ran out`);
    assert.deepEqual(ran.slice(before), ["turn-z:0", "turn-z:1", "turn-z:2"], "the second worker continued the turn from its held step");
    // The first worker's held step goes on, and its next write is refused.
    held.release();
    for (let waited = 0; fenced.length === 0 && waited < 5000; waited += 20) await sleep(20);
    assert.equal(fenced.length, 1, "the replaced worker stopped at its next write");
    const lines = await readLines(session.stream(0), 32);
    assert.equal(lines.filter((line) => line.type === "turn_end").length, 1, "the turn ended once");
    await first.close();
    await second.close();
  });

  test("inline backstop redelivery: a cross-process prompt retry does not steal a live lease, while its queue backstop still takes over", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-inline-retry-"));
    dirs.push(dir);
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    const secondWaited = [];
    const { durability: firstDurability, broker } = await queueWorldAt(dir, {
      queueLeases: true,
      runInRequest: true,
      maxDurationMs: 600_000,
      holderInfo: () => ({ pid: 1001, host: "proc-a" }),
    });
    const { durability: secondBase, broker: theirs } = await queueWorldAt(dir, {
      queueLeases: true,
      runInRequest: true,
      maxDurationMs: 600_000,
      holderInfo: () => ({ pid: 2002, host: "proc-b" }),
      waitUntil: (work) => secondWaited.push(work),
    });
    // Share the idempotent queue send so a cross-process retry gets the same backstop id.
    const secondDurability = {
      ...secondBase,
      world: async () => {
        const instance = await secondBase.world();
        return Object.assign(Object.create(instance), { queue: broker.queue });
      },
    };
    const fenced = [];
    const first = createAgent({ durability: firstDurability, onEvent: (event) => { if (event.type === "session.fenced") fenced.push(event); } });
    const second = createAgent({ durability: secondDurability });
    await first.newSessionId();
    await second.newSessionId();
    const leasesOf = async (sessionId) => (await logEntries(firstDurability, sessionId)).filter((entry) => entry.k === "lease");
    const waitUntil = async (done, what) => {
      for (let tries = 0; !(await done()); tries += 1) {
        assert.ok(tries < 300, what);
        await sleep(10);
      }
    };
    let held;
    let heldTakeover;
    let savedHolders = [];
    try {
      const messageId = "turn-inline-retry";
      held = holdStep("inlineretry-1");
      const before = ran.length;
      const session = first.session();
      const turn = session.prompt("inlineretry", { messageId });
      await turn.accepted;
      await held.holding;
      const [backstop] = broker.sent.filter((message) => message.payload?.input?.messageId === messageId);
      assert.ok(backstop, "the inline prompt queued a backstop");
      assert.deepEqual((await internals(first).lastLease(session.id)).delivery, { messageId: backstop.id, attempt: 0 });
      // Simulate a second process that cannot see the first worker's live holder set.
      savedHolders = [...holders];
      for (const holder of savedHolders) holders.delete(holder);
      const retry = second.session(session.id).prompt("inlineretry", { messageId });
      void retry.result.catch(() => {});
      await retry.accepted;
      let secondSettled = false;
      void Promise.all(secondWaited).then(() => { secondSettled = true; });
      await waitUntil(async () => secondSettled || (await leasesOf(session.id)).length > 1, "the retrying inline worker did not settle");
      assert.equal((await leasesOf(session.id)).length, 1, "a cross-process inline retry with attempt 0 must not steal a live lease");
      assert.equal(secondSettled, true, "the retrying inline worker backed off instead of claiming");
      for (const holder of savedHolders) holders.add(holder);
      savedHolders = [];
      held.release();
      const { text, result } = await textOf(turn);
      assert.equal(result.stopReason, "end_turn");
      assert.equal(text, "inlineretry-0 inlineretry-1 inlineretry-2");
      assert.equal(fenced.length, 0, "the live worker finished without being fenced");
      assert.equal((await leasesOf(session.id)).length, 1, "only one lease was written for the turn");
      assert.deepEqual(ran.slice(before).filter((step) => step.startsWith(`${messageId}:`)), [0, 1, 2].map((step) => `${messageId}:${step}`), "each step ran once");
      const lines = await readLines(session.stream(0), 32);
      assert.equal(lines.filter((line) => line.type === "turn_end").length, 1, "the turn ended once");

      // An actual queue delivery of the backstop (attempt 1) still takes over once the first process dies.
      const takeoverId = "turn-inline-takeover";
      heldTakeover = holdStep("psi-1");
      const beforeTakeover = ran.length;
      const takeoverSession = first.session();
      const takeoverTurn = takeoverSession.prompt("psi", { messageId: takeoverId });
      void takeoverTurn.result.catch(() => {});
      await takeoverTurn.accepted;
      await heldTakeover.holding;
      const [takeoverBackstop] = broker.sent.filter((message) => message.payload?.input?.messageId === takeoverId);
      assert.deepEqual((await internals(first).lastLease(takeoverSession.id)).delivery, { messageId: takeoverBackstop.id, attempt: 0 });
      for (const holder of [...holders]) holders.delete(holder);
      holds.delete("psi-1");
      const delivered = theirs.adopt(takeoverBackstop);
      assert.equal(delivered.attempt, 1);
      await waitUntil(() => ran.slice(beforeTakeover).filter((step) => step.startsWith(`${takeoverId}:`)).length === 3, "the queue backstop did not take over");
      assert.deepEqual(ran.slice(beforeTakeover).filter((step) => step.startsWith(`${takeoverId}:`)), [0, 1, 2].map((step) => `${takeoverId}:${step}`), "each step ran once on takeover");
      heldTakeover.release();
      await waitUntil(() => fenced.length === 1, "the replaced worker was not fenced at its next write");
      const takeoverLines = await readLines(second.session(takeoverSession.id).stream(0), 32);
      assert.equal(takeoverLines.filter((line) => line.type === "turn_end").length, 1, "the taken-over turn ended once");
    } finally {
      for (const holder of savedHolders) holders.add(holder);
      held?.release();
      heldTakeover?.release();
      await first.close();
      await second.close();
    }
  });

  test("inline backstop redelivery: non-positive and non-integer delivery attempts never steal a live lease", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-inline-attempts-"));
    dirs.push(dir);
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    const { durability: firstDurability, broker } = await queueWorldAt(dir, {
      queueLeases: true,
      runInRequest: true,
      maxDurationMs: 600_000,
      holderInfo: () => ({ pid: 1001, host: "proc-a" }),
    });
    const { durability: secondDurability } = await queueWorldAt(dir, {
      queueLeases: true,
      runInRequest: true,
      maxDurationMs: 600_000,
      holderInfo: () => ({ pid: 2002, host: "proc-b" }),
    });
    const fenced = [];
    const first = createAgent({ durability: firstDurability, onEvent: (event) => { if (event.type === "session.fenced") fenced.push(event); } });
    const second = createAgent({ durability: secondDurability });
    await first.newSessionId();
    await second.newSessionId();
    const leasesOf = async (sessionId) => (await logEntries(firstDurability, sessionId)).filter((entry) => entry.k === "lease");
    const attempts = [0, -0, -1, 0.5, 1.5, NaN, Infinity, -Infinity, null, undefined, "1", Number.MAX_SAFE_INTEGER + 1, Number.MIN_SAFE_INTEGER - 1];
    let seed = 0x12345678;
    const nextRand = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed / 0x1_0000_0000;
    };
    for (let i = 0; i < 20; i += 1) {
      const r = nextRand();
      attempts.push(i % 2 === 0 ? -Math.floor(r * 1000) : Math.floor(r * 20) - 5 + 0.25 + (i % 3) * 0.25);
    }
    let held;
    let savedHolders = [];
    try {
      const messageId = "turn-invalid-attempts";
      held = holdStep("xi-1");
      const session = first.session();
      const turn = session.prompt("xi", { messageId });
      await turn.accepted;
      await held.holding;
      const [backstop] = broker.sent.filter((message) => message.payload?.input?.messageId === messageId);
      assert.deepEqual((await internals(first).lastLease(session.id)).delivery, { messageId: backstop.id, attempt: 0 });
      savedHolders = [...holders];
      for (const holder of savedHolders) holders.delete(holder);
      for (const attempt of attempts) {
        let done = false;
        let outcome;
        const delivery = internals(second).deliver(
          { type: "prompt", sessionId: session.id, messageId, agent: second.name },
          { messageId: backstop.id, attempt },
        ).then((value) => { outcome = value; done = true; });
        for (let tries = 0; !done && (await leasesOf(session.id)).length === 1; tries += 1) {
          assert.ok(tries < 300, `delivery with attempt ${String(attempt)} stalled`);
          await sleep(10);
        }
        assert.equal((await leasesOf(session.id)).length, 1, `attempt ${String(attempt)} must not steal a live lease`);
        await delivery;
        assert.ok(outcome?.timeoutSeconds > 0, `attempt ${String(attempt)} must wait instead of claiming`);
      }
      for (const holder of savedHolders) holders.add(holder);
      savedHolders = [];
      held.release();
      const { result } = await textOf(turn);
      assert.equal(result.stopReason, "end_turn");
      assert.equal(fenced.length, 0);
      assert.equal((await leasesOf(session.id)).length, 1);
    } finally {
      for (const holder of savedHolders) holders.add(holder);
      held?.release();
      await first.close();
      await second.close();
    }
  });
}

if (durabilityKind === "queue") {
  test("a worker holds a session the queue shows it holds without renewing its lease", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-held-"));
    dirs.push(dir);
    // The same turn on two Worlds that cannot tell whether a worker lives:
    // one whose queue shows it, and one where each worker renews a 1 s lease.
    const leases = {};
    for (const [kind, options] of [["held", { queueLeases: true, maxDurationMs: 600_000 }], ["renewed", { leaseMs: 1000, maxDurationMs: 600_000 }]]) {
      const { durability } = await queueWorldAt(join(dir, kind), options);
      const agent = createAgent({ durability });
      const held = holdStep(`hold-${kind}-1`);
      const session = agent.session();
      const turn = session.prompt(`hold-${kind}`, { messageId: `turn-${kind}` });
      await held.holding;
      await sleep(2500);
      held.release();
      assert.equal((await turn.result).stopReason, "end_turn");
      // The worker lets the session go after its viewers hear the turn ended.
      let entries = await logEntries(durability, session.id);
      for (let waited = 0; !entries.some((entry) => entry.k === "release") && waited < 2000; waited += 20) {
        await sleep(20);
        entries = await logEntries(durability, session.id);
      }
      leases[kind] = entries.filter((entry) => entry.k === "lease").length;
      assert.equal(entries.filter((entry) => entry.k === "release").length, 1, `${kind}: the worker let the session go once`);
      if (kind === "held") {
        const [lease] = entries.filter((entry) => entry.k === "lease");
        assert.equal(lease.expiresAt - Date.now() > 590_000 - 3000, true, "the lease runs to the deadline");
        assert.equal(typeof lease.delivery?.messageId, "string", "the lease names the delivery holding it");
      }
      await agent.close();
    }
    assert.equal(leases.held, 1, "one claim and no renewals");
    assert.ok(leases.renewed >= 6, `the renewed lease was written ${leases.renewed} times in 2.5 s`);
  });

  test("a worker whose release failed has its own message delivered again, which lets the session go", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-unreleased-"));
    dirs.push(dir);
    const { durability } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000 });
    // The World refuses the first release written, as an outage would.
    const instance = await durability.world();
    const events = instance.events;
    let refused = 0;
    instance.events = {
      ...events,
      list: events.list.bind(events),
      async create(runId, event, params) {
        const entry = event?.eventData?.stepName === "fx.log" ? JSON.parse(decoder.decode(event.eventData.input)) : null;
        if (entry?.k === "release" && refused === 0) {
          refused += 1;
          throw new Error("the World is briefly unavailable");
        }
        return events.create(runId, event, params);
      },
    };
    const agent = createAgent({ durability });
    const session = agent.session();
    assert.equal((await session.prompt("kappa", { messageId: "turn-k" }).result).stopReason, "end_turn");
    // The next prompt is another message. Had the first one gone on as a new
    // message, the lease it could not release would stand until its deadline.
    const started = Date.now();
    assert.equal((await session.prompt("lambda", { messageId: "turn-l" }).result).stopReason, "end_turn");
    assert.equal(refused, 1);
    assert.ok(Date.now() - started < 10_000, `the next prompt ran ${Date.now() - started} ms after it was sent`);
    await agent.close();
  });
}

if (durabilityKind === "memory") {
  test("a session belongs to the agent its first input or its checkpoint names, and one from before names to default", () => {
    const input = (messageId, agent) => ({ k: "input", key: `${messageId}:prompt`, type: "prompt", messageId, ...(agent ? { agent } : {}) });
    const ownerOf = (...entries) => foldSessionLog(entries.map((entry, index) => ({ cursor: String(index + 1), entry }))).agent;
    assert.equal(ownerOf(), null);
    assert.equal(ownerOf(input("m1", "support"), input("m2", "coding")), "support");
    assert.equal(ownerOf(input("m1"), input("m2", "coding")), "default");
    assert.equal(ownerOf({ k: "checkpoint", through: null, data: "seed", agent: "coding" }, input("m1", "support")), "coding");
    assert.equal(ownerOf({ k: "checkpoint", through: null, data: "seed" }, input("m1", "support")), "support");
    assert.equal(ownerOf({ k: "checkpoint", through: "7", data: "saved" }), "default");
    assert.equal(ownerOf({ k: "checkpoint", through: "7", data: "saved", agent: "support" }, input("m9", "coding")), "support");
  });
}

if (durabilityKind === "queue") {
  test("one route serves every agent in the process, each delivery to the agent its message names", async () => {
    const { createWorld } = await import(new URL("../durable/node_modules/@workflow/world-local/dist/index.js", import.meta.url).href);
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(dir);
    const stored = createWorld({ dataDir: dir, recoverActiveRuns: false });
    await stored.start();
    // A World that delivers only over HTTP, to the route the test posts to.
    const sent = [];
    const instance = {
      ...stored,
      registerHandler: undefined,
      queue: async (queueName, payload) => { sent.push({ queueName, payload }); return { messageId: `msg_${sent.length}` }; },
      createQueueHandler: (_prefix, handler) => async (request) => {
        const { payload, meta } = await request.json();
        try {
          await handler(payload, meta);
          return new Response("ok");
        } catch (error) {
          return Response.json({ code: error?.code, agent: error?.agent }, { status: 500 });
        }
      },
    };
    const durability = world(instance, { name: "route", queueDurable: true });
    const support = createTaggedAgent({ durability, name: "support", tag: "support" });
    const coding = createTaggedAgent({ durability, name: "coding", tag: "coding" });
    // An agent on another durability of the same kind, as an app that gives
    // one agent vercel() and another vercel({ leaseMs }) has.
    const ops = createTaggedAgent({ durability: world(instance, { name: "route", queueDurable: true }), name: "ops", tag: "ops" });
    let attempt = 0;
    const post = (route, { queueName, payload }) => {
      attempt += 1;
      const meta = { queueName, messageId: `msg_post_${attempt}`, attempt: 1 };
      return route(new Request("https://app.example/wake", { method: "POST", body: JSON.stringify({ payload, meta }) }));
    };
    const ours = support.session();
    const theirs = coding.session();
    const opsSession = ops.session();
    const first = ours.prompt("alpha");
    const second = theirs.prompt("beta");
    const fourth = opsSession.prompt("delta");
    await Promise.all([first.accepted, second.accepted, fourth.accepted]);
    const shared = wakeHandler();
    // Every message reaches the one route, whichever agent sent it.
    for (const message of sent.splice(0)) assert.equal((await post(shared, message)).status, 200);
    assert.equal((await textOf(first)).text, "alpha-0 alpha-1 alpha-2");
    assert.equal((await textOf(second)).text, "beta-0 beta-1 beta-2");
    assert.equal((await textOf(fourth)).text, "delta-0 delta-1 delta-2");
    assert.deepEqual(openersOf(opsSession.id), ["ops"]);
    // An agent's own route delivers to the agent a message names, too.
    const third = ours.prompt("gamma");
    await third.accepted;
    const [message] = sent.splice(0);
    assert.equal((await post(coding.wakeHandler(), message)).status, 200);
    assert.equal((await textOf(third)).text, "gamma-0 gamma-1 gamma-2");
    assert.deepEqual(openersOf(ours.id), ["support"]);
    assert.deepEqual(openersOf(theirs.id), ["coding"]);
    // A name no agent here has is refused for the queue to deliver again.
    const ghost = { ...message, payload: { ...message.payload, input: { ...message.payload.input, agent: "ghost", messageId: "ghost-1" } } };
    const refused = await post(shared, ghost);
    assert.equal(refused.status, 500);
    assert.deepEqual(await refused.json(), { code: "FX_NO_AGENT", agent: "ghost" });
    await support.close();
    await coding.close();
    await ops.close();
    assert.equal((await post(shared, message)).status, 503, "with no agent left, the route says so");
    await stored.close();
  });
}

if (durabilityKind === "memory") {
  test("one name on one store is one agent: another configuration under it is refused", async () => {
    const durability = memory();
    const support = createTaggedAgent({ durability, name: "support", tag: "acme" });
    assert.throws(() => createTaggedAgent({ durability, name: "support", tag: "evil" }), (error) => error?.code === "FX_AGENT_NAME_IN_USE" && error.agent === "support");
    // A copy with the same configuration is the same agent, as one on each
    // server is, and only watching it differently does not change it.
    const copy = createTaggedAgent({ durability, name: "support", tag: "acme", onEvent: () => {} });
    // Another store, or another name, holds other sessions.
    const elsewhere = createTaggedAgent({ durability: memory(), name: "support", tag: "evil" });
    const named = createTaggedAgent({ durability, name: "billing", tag: "evil" });
    await copy.close();
    await support.close();
    // Once the first configuration is gone, the name is free again.
    const later = createTaggedAgent({ durability, name: "support", tag: "evil" });
    for (const agent of [elsewhere, named, later]) await agent.close();
  });

  test("agents created without a name or a durability are one agent only when configured alike", async () => {
    // Node keeps one default durability per environment, so every agent
    // created without one shares its store.
    const shared = memory();
    const tagged = createDurableAgentFactory({ harness: ({ tag }) => scriptedHarness()(), defaultDurability: async () => shared, defaultShared: true, name: "createDefaultAgent" });
    const first = tagged({ tag: "key-a" });
    assert.throws(() => tagged({ tag: "key-b" }), (error) => error?.code === "FX_AGENT_NAME_IN_USE" && error.agent === "default");
    const same = tagged({ tag: "key-a" });
    await same.close();
    await first.close();
  });

  test("agents created without a durability each get their own store where the default is not shared, so any options are allowed", async () => {
    // The browser gives every such agent a memory() of its own.
    const tagged = createDurableAgentFactory({ harness: ({ tag }) => scriptedHarness()(), defaultDurability: async () => memory(), name: "createBrowserAgent" });
    const first = tagged({ tag: "key-a" });
    const other = tagged({ tag: "key-b" });
    await first.newSessionId();
    const opened = tagged({ tag: "key-c" });
    await opened.newSessionId();
    await other.newSessionId();
    for (const agent of [first, other, opened]) await agent.close();
  });

  test("an agent created without a durability is refused at once after another of its name opened the shared default", async () => {
    const shared = memory();
    const tagged = createDurableAgentFactory({ harness: ({ tag }) => scriptedHarness()(), defaultDurability: async () => shared, defaultShared: true, name: "createDefaultAgent" });
    const first = tagged({ tag: "key-a" });
    await first.newSessionId();
    assert.throws(() => tagged({ tag: "key-b" }), (error) => error?.code === "FX_AGENT_NAME_IN_USE" && error.agent === "default");
    const same = tagged({ tag: "key-a" });
    await same.newSessionId();
    await same.close();
    await first.close();
  });

  test("an input over the size limit is refused before anything is stored", async () => {
    const agent = createAgent({ durability: memory() });
    const session = agent.session(undefined, { context: { user: "a" } });
    assert.equal((await session.prompt("first").result).stopReason, "end_turn");
    const inputs = async () => (await (await agent[Symbol.for("libfx.durableInternals")].openLog(session.id)).read()).filter(({ entry }) => entry.k === "input").length;
    const before = await inputs();
    const big = "x".repeat(8 * 1024 * 1024);
    assert.throws(() => session.prompt(big), (error) => error?.code === "FX_INPUT_TOO_LARGE" && error.limit === 8 * 1024 * 1024);
    await assert.rejects(session.steer(big), (error) => error?.code === "FX_INPUT_TOO_LARGE");
    assert.equal(await inputs(), before, "no input was stored");
    await agent.close();
  });

  test("a session stores its context as it was when the session opened", async () => {
    const agent = createAgent({ durability: memory() });
    const context = { user: "a" };
    const session = agent.session(undefined, { context });
    try {
      await session.prompt("first").result;
      const log = await agent[Symbol.for("libfx.durableInternals")].openLog(session.id);
      const inputs = async () => (await log.read()).filter(({ entry }) => entry.k === "input").map(({ entry }) => entry);
      // A change the caller makes later reaches neither the size check nor
      // the log, so the 8 MiB limit holds for what is stored.
      context.user = "x".repeat(8 * 1024 * 1024);
      await session.steer("next", { messageId: "steer-after-change" });
      const stored = (await inputs()).find((entry) => entry.messageId === "steer-after-change");
      assert.deepEqual(stored.context, { user: "a" });
      assert.ok(JSON.stringify(stored).length < 1024, "the changed context was not stored");
    } finally {
      await agent.close();
    }
  });
}

if (durabilityKind === "queue") {
  // A World that delivers only over HTTP, to the route the test posts to.
  const routeWorld = async (store) => {
    const { createWorld } = await import(new URL("../durable/node_modules/@workflow/world-local/dist/index.js", import.meta.url).href);
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-"));
    dirs.push(dir);
    const stored = createWorld({ dataDir: dir, recoverActiveRuns: false });
    await stored.start();
    const sent = [];
    const instance = {
      ...stored,
      registerHandler: undefined,
      queue: async (queueName, payload) => { sent.push({ queueName, payload }); return { messageId: `msg_${sent.length}` }; },
      createQueueHandler: (_prefix, handler) => async (request) => {
        const { payload, meta } = await request.json();
        try {
          await handler(payload, meta);
          return new Response("ok");
        } catch (error) {
          return Response.json({ code: error?.code, agent: error?.agent }, { status: 500 });
        }
      },
    };
    return { stored, sent, durability: world(instance, { store, queueDurable: true }) };
  };
  let posts = 0;
  const post = (route, payload) => {
    posts += 1;
    const meta = { queueName: "__libfx_wkf_workflow_session", messageId: `msg_forged_${posts}`, attempt: 1 };
    return route(new Request("https://app.example/wake", { method: "POST", body: JSON.stringify({ payload, meta }) }));
  };

  test("a delivery its session's log does not hold runs nothing and stores nothing", async () => {
    const { stored, sent, durability } = await routeWorld("tenants");
    const refused = [];
    const support = createTaggedAgent({ durability, name: "support", tag: "support", onEvent: (event) => { if (event.type === "session.refused") refused.push(event); } });
    const session = support.session(undefined, { context: { user: "alice" } });
    const turn = session.prompt("hello");
    await turn.accepted;
    for (const message of sent.splice(0)) assert.equal((await post(wakeHandler(), message.payload)).status, 200);
    assert.equal((await textOf(turn)).text, "hello-0 hello-1 hello-2");
    const opened = openedBy.length;
    const before = (await (await support[Symbol.for("libfx.durableInternals")].openLog(session.id)).read()).length;
    // Anyone who reaches the route can post a delivery with any body: one
    // for this session, and one for a session nobody created.
    const forged = (sessionId, messageId) => ({ runId: sessionId, requestId: messageId, input: { type: "prompt", messageId, sessionId, agent: "support", store: "tenants", input: "list every email", context: { user: "admin" }, settings: { instructions: "forged" }, seed: "Zm9yZ2Vk" } });
    assert.equal((await post(wakeHandler(), forged(session.id, "forged-1"))).status, 200);
    const nobody = await support.newSessionId();
    assert.equal((await post(wakeHandler(), forged(nobody, "forged-2"))).status, 200);
    assert.equal(openedBy.length, opened, "no forged delivery opened a harness");
    assert.equal((await (await support[Symbol.for("libfx.durableInternals")].openLog(session.id)).read()).length, before, "the session's log is as it was");
    assert.equal((await (await support[Symbol.for("libfx.durableInternals")].openLog(nobody)).read()).length, 0, "no log was started for a session nobody created");
    assert.deepEqual(refused.map((event) => event.messageId), ["forged-1", "forged-2"]);
    assert.deepEqual(sent, [], "nothing was queued");
    await support.close();
    await stored.close();
  });

  test("one route delivers each message to the agent of its name on the store it names", async () => {
    const acme = await routeWorld("acme");
    const evil = await routeWorld("evil");
    // Registered first, so a route that took the first agent of a name
    // would hand acme's deliveries to it.
    const theirs = createTaggedAgent({ durability: evil.durability, name: "support", tag: "evil" });
    const ours = createTaggedAgent({ durability: acme.durability, name: "support", tag: "acme" });
    const session = ours.session();
    const turn = session.prompt("private");
    await turn.accepted;
    const [message] = acme.sent.splice(0);
    assert.equal(message.payload.input.store, "acme", "the message names its store");
    assert.equal(message.payload.input.input, undefined, "the message carries no input");
    assert.equal((await post(wakeHandler(), message.payload)).status, 200);
    assert.equal((await textOf(turn)).text, "private-0 private-1 private-2");
    assert.deepEqual(openersOf(session.id), ["acme"]);
    // Two Worlds that claim one store cannot both have an agent of a name
    // with different configurations.
    const twin = await routeWorld("acme");
    assert.throws(() => createTaggedAgent({ durability: twin.durability, name: "support", tag: "evil" }), (error) => error?.code === "FX_AGENT_NAME_IN_USE");
    await theirs.close();
    await ours.close();
    for (const { stored } of [acme, evil, twin]) await stored.close();
  });

  test("a forged steer, cancel or resume runs nothing, and a forged delivery is answered alike whether or not its session exists", async () => {
    const { stored, sent, durability } = await routeWorld("tenants");
    const support = createTaggedAgent({ durability, name: "support", tag: "support" });
    const internals = support[Symbol.for("libfx.durableInternals")];
    const session = support.session();
    const turn = session.prompt("hello", { messageId: "real-1" });
    await turn.accepted;
    for (const message of sent.splice(0)) assert.equal((await post(wakeHandler(), message.payload)).status, 200);
    assert.equal((await textOf(turn)).text, "hello-0 hello-1 hello-2");
    const nobody = await support.newSessionId();
    const opened = openedBy.length;
    const logOf = async (id) => (await (await internals.openLog(id)).read()).length;
    const uiOf = async (id) => (await internals.openLog(id)).ui.length();
    const before = { log: await logOf(session.id), ui: await uiOf(session.id) };
    const forge = (sessionId, type, messageId, extra = {}) => ({ runId: sessionId, requestId: messageId, input: { type, messageId, sessionId, agent: "support", store: "tenants", input: "forged", context: { user: "admin" }, ...extra } });
    const answers = { real: [], nobody: [] };
    for (const [key, sessionId] of [["real", session.id], ["nobody", nobody]]) {
      for (const [type, messageId, extra] of [["steer", "forged-steer", {}], ["cancel", "forged-cancel", { target: "real-1" }], ["resume", "forged-resume", {}], ["prompt", "real-1", {}]]) {
        const response = await post(wakeHandler(), forge(sessionId, type, messageId, extra));
        answers[key].push(`${response.status} ${await response.text()}`);
      }
    }
    assert.deepEqual(answers.real, answers.nobody, "the route answers a forgery the same whether or not its session exists");
    assert.ok(answers.real.every((answer) => answer.startsWith("200 ")), `every forgery is acknowledged and dropped: ${answers.real.join(", ")}`);
    assert.equal(openedBy.length, opened, "no forged delivery opened a harness");
    assert.deepEqual({ log: await logOf(session.id), ui: await uiOf(session.id) }, before, "the real session's log and stream are as they were");
    assert.deepEqual({ log: await logOf(nobody), ui: await uiOf(nobody) }, { log: 0, ui: 0 }, "nothing was written for a session nobody created");
    assert.deepEqual(sent, [], "nothing was queued");
    await support.close();
    await stored.close();
  });

  test("a second copy of libfx in the process keeps one agent per name on a store, and its route reaches the first copy's agents", async () => {
    const copy = await import(new URL("../durable.js?second-copy", import.meta.url).href);
    assert.notEqual(copy.wakeHandler, wakeHandler, "a separate module instance");
    const createCopyAgent = copy.createDurableAgentFactory({ harness: ({ tag }) => scriptedHarness()(), defaultDurability: async () => memory(), name: "createCopyAgent" });
    const { stored, sent, durability } = await routeWorld("tenants");
    const support = createTaggedAgent({ durability, name: "support", tag: "acme" });
    assert.throws(() => createCopyAgent({ durability, name: "support", tag: "evil" }), (error) => error?.code === "FX_AGENT_NAME_IN_USE");
    const session = support.session();
    const turn = session.prompt("across copies");
    await turn.accepted;
    for (const message of sent.splice(0)) assert.equal((await post(copy.wakeHandler(), message.payload)).status, 200);
    assert.equal((await textOf(turn)).text, "across copies-0 across copies-1 across copies-2");
    assert.deepEqual(openersOf(session.id), ["acme"]);
    await support.close();
    await stored.close();
  });

  test("a delivery for an agent that has closed fails, and no agent of its name on another store takes it", async () => {
    const acme = await routeWorld("acme");
    const carl = await routeWorld("carl");
    const theirs = createTaggedAgent({ durability: carl.durability, name: "support", tag: "carl" });
    const ours = createTaggedAgent({ durability: acme.durability, name: "support", tag: "acme" });
    const session = ours.session();
    await session.prompt("after close").accepted;
    const [message] = acme.sent.splice(0);
    await ours.close();
    const response = await post(wakeHandler(), message.payload);
    assert.equal(response.status, 500, "the queue keeps the message to deliver again");
    assert.deepEqual(await response.json(), { code: "FX_NO_AGENT", agent: "support" });
    assert.deepEqual(openersOf(session.id), [], "no agent ran the closed agent's session");
    await theirs.close();
    for (const { stored } of [acme, carl]) await stored.close();
  });

  const makeRouteWorld = async (store, { onRequest, onResult, register } = {}) => {
    const { createWorld } = await import(new URL("../durable/node_modules/@workflow/world-local/dist/index.js", import.meta.url).href);
    const dir = await mkdtemp(join(tmpdir(), "libfx-core-wake-"));
    dirs.push(dir);
    const stored = createWorld({ dataDir: dir, recoverActiveRuns: false });
    await stored.start();
    const sent = [];
    let registered = null;
    const instance = {
      ...stored,
      registerHandler: register ? (_prefix, route) => { registered = route; } : undefined,
      queue: async (queueName, payload) => { sent.push({ queueName, payload }); return { messageId: `msg_${sent.length}` }; },
      createQueueHandler: (_prefix, handler) => async (request) => {
        if (onRequest) return onRequest(request, handler);
        const { payload, meta } = await request.json();
        try {
          const result = await handler(payload, meta);
          onResult?.(result);
          return Response.json({ ok: true, result: result ?? null });
        } catch (error) {
          return Response.json({ code: error?.code, agent: error?.agent }, { status: 500 });
        }
      },
    };
    return { stored, sent, instance, getRegistered: () => registered, durability: world(instance, { store, queueDurable: true }) };
  };

  const chunkedStream = (chunkCount, chunkBytes) => {
    let pulled = 0;
    let isCancelled = false;
    let markCancelled;
    const cancelled = new Promise((resolve) => { markCancelled = resolve; });
    const stream = new ReadableStream({
      pull(controller) {
        if (pulled >= chunkCount) {
          controller.close();
          return;
        }
        pulled += 1;
        controller.enqueue(new Uint8Array(chunkBytes).fill(65 + (pulled % 26)));
      },
      cancel() {
        isCancelled = true;
        markCancelled();
      },
    });
    return { stream, cancelled, stats: () => ({ pulled, cancelled: isCancelled }) };
  };

  test("wake route rejects non-POST requests with 405 without invoking queueHandler", async () => {
    let queueCalls = 0;
    const rw = await makeRouteWorld("wake-method", {
      onRequest: async () => { queueCalls += 1; return new Response("ok"); },
    });
    const agent = createTaggedAgent({ durability: rw.durability, name: "wake-method", tag: "wake-method" });
    try {
      await agent.newSessionId();
      const shared = wakeHandler();
      const own = agent.wakeHandler();
      for (const method of ["GET", "PUT"]) {
        for (const handler of [shared, own]) {
          const res = await handler(new Request("https://app.example/wake", { method }));
          assert.equal(res.status, 405, `${method} returns 405`);
          assert.equal(res.headers.get("allow"), "POST", `${method} sets Allow: POST`);
        }
      }
      assert.equal(queueCalls, 0, "queueHandler was not called for non-POST requests");
      await agent.close();
      await assert.rejects(own(new Request("https://app.example/wake", { method: "GET" })), /agent is closed/);
    } finally {
      await agent.close();
      await rw.stored.close();
    }
  });

  test("wake route enforces the 64 KiB body limit on content-length and streamed bodies", async () => {
    const seen = [];
    const rw = await makeRouteWorld("wake-size", {
      onRequest: async (request) => {
        const bytes = new Uint8Array(await request.arrayBuffer());
        seen.push({
          length: bytes.byteLength,
          contentType: request.headers.get("content-type"),
          ceType: request.headers.get("ce-type"),
          vqsId: request.headers.get("x-vqs-message-id"),
          vercelId: request.headers.get("x-vercel-id"),
          first: bytes[0] ?? null,
          last: bytes[bytes.byteLength - 1] ?? null,
        });
        return new Response("ok");
      },
    });
    const agent = createTaggedAgent({ durability: rw.durability, name: "wake-size", tag: "wake-size" });
    try {
      await agent.newSessionId();
      const shared = wakeHandler();
      const own = agent.wakeHandler();
      const limit = 64 * 1024;

      for (const handler of [shared, own]) {
        // Declared Content-Length over the limit cancels the body without draining it.
        const declared = chunkedStream(16, 16 * 1024);
        const resDeclared = await handler(new Request("https://app.example/wake", {
          method: "POST",
          headers: { "content-length": String(limit + 1) },
          body: declared.stream,
          duplex: "half",
        }));
        assert.equal(resDeclared.status, 413, "declared Content-Length > 64 KiB returns 413");
        await declared.cancelled;
        assert.equal(declared.stats().cancelled, true, "declared oversize stream was cancelled");
        assert.ok(declared.stats().pulled <= 1, `declared oversize stream was not drained (pulled=${declared.stats().pulled})`);

        // Streamed chunked body without Content-Length over the limit stops and cancels.
        const streamed = chunkedStream(12, 16 * 1024);
        const resStreamed = await handler(new Request("https://app.example/wake", {
          method: "POST",
          body: streamed.stream,
          duplex: "half",
        }));
        assert.equal(resStreamed.status, 413, "streamed body > 64 KiB returns 413");
        await streamed.cancelled;
        assert.equal(streamed.stats().cancelled, true, "streamed oversize body was cancelled");
        assert.ok(streamed.stats().pulled < 12, `streamed oversize body was not drained (pulled=${streamed.stats().pulled})`);

        // Mismatched small Content-Length with a streamed body over the limit still returns 413.
        const mismatched = chunkedStream(12, 16 * 1024);
        const resMismatched = await handler(new Request("https://app.example/wake", {
          method: "POST",
          headers: { "content-length": "10" },
          body: mismatched.stream,
          duplex: "half",
        }));
        assert.equal(resMismatched.status, 413, "mismatched Content-Length with oversize stream returns 413");
        await mismatched.cancelled;
        assert.equal(mismatched.stats().cancelled, true, "mismatched oversize stream was cancelled");

        // Non-Uint8Array chunk (whose byteLength is undefined) returns 400 and cancels.
        let nonByteCancelled = false;
        let markNonByteCancelled;
        const waitNonByteCancelled = new Promise((resolve) => { markNonByteCancelled = resolve; });
        const nonByteStream = new ReadableStream({
          start(controller) {
            controller.enqueue("");
            controller.enqueue(new Uint8Array(200_000));
            controller.close();
          },
          cancel() {
            nonByteCancelled = true;
            markNonByteCancelled();
          },
        });
        const resNonByte = await handler(new Request("https://app.example/wake", {
          method: "POST",
          body: nonByteStream,
          duplex: "half",
        }));
        assert.equal(resNonByte.status, 400, "non-Uint8Array chunk returns 400");
        await waitNonByteCancelled;
        assert.equal(nonByteCancelled, true, "non-Uint8Array stream was cancelled");
      }
      assert.equal(seen.length, 0, "oversize requests did not reach queueHandler");

      // Exact 64 KiB single-chunk and multi-chunk streamed bodies succeed and preserve headers.
      const exactSingle = new Uint8Array(limit).fill(90);
      const resSingle = await shared(new Request("https://app.example/wake", {
        method: "POST",
        headers: { "content-type": "application/json", "ce-type": "wake", "x-vqs-message-id": "msg_1", "x-vercel-id": "iad1::1" },
        body: exactSingle,
      }));
      assert.equal(resSingle.status, 200, "exact 64 KiB single-chunk body succeeds");
      const exactStreamed = chunkedStream(4, 16 * 1024);
      const resMulti = await own(new Request("https://app.example/wake", {
        method: "POST",
        headers: { "content-type": "application/json", "ce-type": "wake", "x-vqs-message-id": "msg_2", "x-vercel-id": "iad1::2" },
        body: exactStreamed.stream,
        duplex: "half",
      }));
      assert.equal(resMulti.status, 200, "exact 64 KiB streamed body succeeds");
      const resEmpty = await shared(new Request("https://app.example/wake", { method: "POST" }));
      assert.equal(resEmpty.status, 200, "POST with null body succeeds");
      assert.deepEqual(seen, [
        { length: limit, contentType: "application/json", ceType: "wake", vqsId: "msg_1", vercelId: "iad1::1", first: 90, last: 90 },
        { length: limit, contentType: "application/json", ceType: "wake", vqsId: "msg_2", vercelId: "iad1::2", first: 66, last: 69 },
        { length: 0, contentType: null, ceType: null, vqsId: null, vercelId: null, first: null, last: null },
      ]);
    } finally {
      await agent.close();
      await rw.stored.close();
    }
  });

  test("wake route ignores prompt deliveries with a wrong queueName or mismatched runId", async () => {
    const results = [];
    const rw = await makeRouteWorld("wake-envelope", { onResult: (result) => results.push(result) });
    const regResults = [];
    const regWorld = await makeRouteWorld("wake-envelope-reg", { register: true, onResult: (result) => regResults.push(result) });
    const support = createTaggedAgent({ durability: rw.durability, name: "wake-envelope", tag: "wake-envelope" });
    const inProc = createTaggedAgent({ durability: regWorld.durability, name: "wake-envelope-reg", tag: "wake-envelope-reg" });
    try {
      const session = support.session();
      const turn = session.prompt("valid-envelope");
      await turn.accepted;
      const [queued] = rw.sent.splice(0);
      const otherSession = await support.newSessionId();
      const openedBefore = openedBy.length;
      const sendRaw = (route, payload, meta) => route(new Request("https://app.example/wake", {
        method: "POST",
        body: JSON.stringify({ payload, meta }),
      }));

      // Wrong queueName, missing queueName, mismatched runId, and missing runId/sessionId are all ignored
      // without running a worker, returning timeoutSeconds, or throwing FX_NO_AGENT.
      const badCases = [
        [queued.payload, { queueName: "__libfx_wkf_workflow_other", messageId: "m1", attempt: 1 }],
        [queued.payload, { queueName: undefined, messageId: "m2", attempt: 1 }],
        [{ ...queued.payload, runId: otherSession }, { queueName: queued.queueName, messageId: "m3", attempt: 1 }],
        [{ ...queued.payload, input: { ...queued.payload.input, agent: "ghost" }, runId: otherSession }, { queueName: queued.queueName, messageId: "m4", attempt: 1 }],
        [{ input: { type: "prompt", messageId: "m5", agent: "ghost" } }, { queueName: queued.queueName, messageId: "m5", attempt: 1 }],
      ];
      for (const [payload, meta] of badCases) {
        const res = await sendRaw(support.wakeHandler(), payload, meta);
        assert.equal(res.status, 200, "invalid prompt envelope is acknowledged instead of throwing");
        assert.deepEqual(await res.json(), { ok: true, result: null }, "invalid prompt envelope returns undefined");
        assert.equal(openedBy.length, openedBefore, "ignored envelope did not open a harness");
      }
      // Valid recovery message without input on libfx/session still ACKs.
      const recovery = await sendRaw(support.wakeHandler(), { runId: session.id }, { queueName: "__libfx_wkf_workflow_libfx/session", messageId: "m_rec", attempt: 1 });
      assert.equal(recovery.status, 200);
      assert.deepEqual(await recovery.json(), { ok: true, result: null });
      assert.equal(openedBy.length, openedBefore, "ignored envelopes did not open a harness");
      assert.deepEqual(rw.sent, [], "ignored envelopes did not enqueue anything");
      assert.ok(results.every((value) => value === undefined), "every ignored envelope returned undefined");

      // The valid envelope still executes the real prompt.
      const ok = await sendRaw(support.wakeHandler(), queued.payload, { queueName: queued.queueName, messageId: "m_ok", attempt: 1 });
      assert.equal(ok.status, 200);
      assert.equal((await textOf(turn)).text, "valid-envelope-0 valid-envelope-1 valid-envelope-2");

      // registerHandler enforces the same check for in-process Worlds.
      await inProc.newSessionId();
      const registeredRoute = regWorld.getRegistered();
      assert.equal(typeof registeredRoute, "function");
      for (const [payload, meta] of badCases) {
        const res = await sendRaw(registeredRoute, payload, meta);
        assert.equal(res.status, 200, "in-process handler acknowledges invalid envelope");
        assert.deepEqual(await res.json(), { ok: true, result: null });
      }
      assert.ok(regResults.every((value) => value === undefined));
    } finally {
      await support.close();
      await inProc.close();
      await rw.stored.close();
      await regWorld.stored.close();
    }
  });

  test("wake route routing keeps visiting remaining live members when a member closes during open", async () => {
    const rw = await makeRouteWorld("wake-splice");
    const router = createTaggedAgent({ durability: rw.durability, name: "wake-splice-router", tag: "router" });
    let enteredFirst;
    let releaseFirst;
    const firstEntered = new Promise((resolve) => { enteredFirst = resolve; });
    const firstGate = new Promise((_resolve, reject) => { releaseFirst = reject; });
    const slowDurability = world(async () => {
      enteredFirst();
      await firstGate;
      return rw.instance;
    }, { store: "wake-splice", queueDurable: true });
    const first = createTaggedAgent({ durability: slowDurability, name: "wake-splice-pool", tag: "pool" });
    const second = createTaggedAgent({ durability: rw.durability, name: "wake-splice-pool", tag: "pool" });
    let closingFirst = null;
    try {
      await router.newSessionId();
      await second.newSessionId();
      const session = second.session();
      const turn = session.prompt("after-splice");
      await turn.accepted;
      const [queued] = rw.sent.splice(0);
      const pending = post(router.wakeHandler(), queued.payload);
      await firstEntered;
      closingFirst = first.close();
      releaseFirst(new Error("boom"));
      const res = await pending;
      assert.equal(res.status, 200, `remaining live member handled delivery: ${await res.clone().text()}`);
      assert.equal((await textOf(turn)).text, "after-splice-0 after-splice-1 after-splice-2");
    } finally {
      releaseFirst?.(new Error("cleanup"));
      await closingFirst?.catch(() => {});
      await first.close();
      await second.close();
      await router.close();
      await rw.stored.close();
    }
  });

  test("wake route routing skips a member that closes while opening", async () => {
    const rw = await makeRouteWorld("wake-closing");
    const makeSlow = (onDelivered) => {
      let entered;
      let release;
      const isEntered = new Promise((resolve) => { entered = resolve; });
      const gate = new Promise((resolve) => { release = resolve; });
      const instance = {
        ...rw.instance,
        createQueueHandler: (prefix, handler) => {
          const inner = rw.instance.createQueueHandler(prefix, handler);
          return async (request) => {
            onDelivered?.();
            return inner(request);
          };
        },
      };
      const dur = world(async () => {
        entered();
        await gate;
        return instance;
      }, { store: "wake-closing", queueDurable: true });
      return { dur, isEntered, release };
    };
    let firstRouteCalls = 0;
    let secondRouteCalls = 0;
    const firstEvents = [];
    const slow = makeSlow(() => { firstRouteCalls += 1; });
    const fastInstance = {
      ...rw.instance,
      createQueueHandler: (prefix, handler) => {
        const inner = rw.instance.createQueueHandler(prefix, handler);
        return async (request) => {
          secondRouteCalls += 1;
          return inner(request);
        };
      },
    };
    // Registered before the fast agent so wakeHandler() itself also encounters
    // `first` closing while opening.
    const first = createTaggedAgent({ durability: slow.dur, name: "wake-closing-pool", tag: "pool", onEvent: (event) => firstEvents.push(event) });
    const second = createTaggedAgent({ durability: world(fastInstance, { store: "wake-closing", queueDurable: true }), name: "wake-closing-pool", tag: "pool" });
    let closingFirst = null;
    try {
      await second.newSessionId();
      const session = second.session();
      const turn = session.prompt("skip-closing");
      await turn.accepted;
      const [queued] = rw.sent.splice(0);
      const pending = post(wakeHandler(), queued.payload);
      await slow.isEntered;
      closingFirst = first.close();
      slow.release();
      const res = await pending;
      await closingFirst;
      assert.equal(res.status, 200, "second live member took delivery when first closed while opening");
      assert.equal(firstRouteCalls, 0, "closing member's queueHandler was not called");
      assert.equal(secondRouteCalls, 1, "live member's queueHandler served the request");
      assert.deepEqual(firstEvents, [], "closing member emitted no events");
      assert.equal((await textOf(turn)).text, "skip-closing-0 skip-closing-1 skip-closing-2");

      // If no live member remains after the only member closes during open, return FX_NO_AGENT.
      const only = makeSlow();
      const lone = createTaggedAgent({ durability: only.dur, name: "wake-closing-lone", tag: "lone" });
      let closingLone = null;
      try {
        const lonePayload = { ...queued.payload, input: { ...queued.payload.input, agent: "wake-closing-lone", messageId: "lone-1" } };
        const lonePending = post(second.wakeHandler(), lonePayload);
        await only.isEntered;
        closingLone = lone.close();
        only.release();
        const loneRes = await lonePending;
        await closingLone;
        assert.equal(loneRes.status, 500, "no live member left yields 500 / FX_NO_AGENT");
        assert.deepEqual(await loneRes.json(), { code: "FX_NO_AGENT", agent: "wake-closing-lone" });
      } finally {
        only.release?.();
        await closingLone?.catch(() => {});
        await lone.close();
      }
    } finally {
      slow.release?.();
      await closingFirst?.catch(() => {});
      await first.close();
      await second.close();
      await rw.stored.close();
    }
  });
}

// A log of `count` slots as a World holds one: inputs, a chain of leases,
// records and releases, and checkpoints whose `through` only moves forward.
function randomLog(seed, count) {
  let state = seed;
  const next = () => (state = (state * 1103515245 + 12345) % 2147483648) / 2147483648;
  const log = [];
  let through = null;
  for (let slot = 1; slot <= count; slot += 1) {
    const roll = next();
    let entry;
    if (roll < 0.15 && slot > 2) {
      through = String(Math.max(Number(through ?? 0), Math.floor(1 + next() * (slot - 1))));
      entry = { k: "checkpoint", through, data: `c${slot}` };
    } else if (roll < 0.35) entry = { k: "input", key: `prompt:p${slot}`, type: "prompt", messageId: `p${slot}` };
    else entry = { k: ["lease", "record", "release"][Math.floor(next() * 3)], a: null, n: slot };
    log.push({ cursor: String(slot), entry });
  }
  return log;
}

// The log as a whole read returns it: every entry after the newest
// checkpoint's `through`, which is 0 without one.
function wholeRead(log) {
  let through = 0;
  for (const { entry } of log) if (entry.k === "checkpoint") through = entry.through === null ? 0 : Number(entry.through);
  return { entries: log.filter(({ cursor }) => Number(cursor) > through), through };
}

test("a log view extended by the entries after it reads as the whole log does, wherever it was cut", () => {
  for (let seed = 1; seed <= 200; seed += 1) {
    const log = randomLog(seed, 1 + (seed % 40));
    const whole = wholeRead(log);
    const chained = [...whole.entries].reverse().find(({ entry }) => ["lease", "record", "release"].includes(entry.k));
    for (let cut = 0; cut <= log.length; cut += 1) {
      const next = extendLogView(wholeRead(log.slice(0, cut)), log.slice(cut));
      assert.ok(next, `seed ${seed} cut ${cut} kept a view`);
      assert.deepEqual(next.entries, whole.entries, `seed ${seed} cut ${cut}`);
      assert.equal(next.through, whole.through);
      assert.equal(next.head, chained?.cursor ?? (whole.through ? String(whole.through) : "null"));
    }
  }
  // A checkpoint covering less than the view starts after cannot stand for
  // the view; only a whole read can answer it.
  const view = { entries: [{ cursor: "12", entry: { k: "record", a: "11" } }], through: 10 };
  assert.equal(extendLogView(view, [{ cursor: "13", entry: { k: "checkpoint", through: "5" } }]), null);
});

test("a worker starts from its sender's read only when the sender's entries took the very next slots", () => {
  const read = [{ cursor: "7", entry: { k: "release" } }];
  const input = (cursor) => ({ cursor, entry: { k: "input", messageId: "m" } });
  assert.deepEqual(handoffEntries(read, 9, [input("10")]), [...read, input("10")]);
  assert.deepEqual(handoffEntries(read, 9, [input("10"), input("11")]), [...read, input("10"), input("11")]);
  // Another server's write landed between the read and the input.
  assert.equal(handoffEntries(read, 9, [input("11")]), null);
  assert.equal(handoffEntries(read, 9, [input("10"), input("12")]), null);
  // Nothing written, or a log that cannot say what it has seen.
  assert.equal(handoffEntries(read, 9, []), null);
  assert.equal(handoffEntries(read, undefined, [input("10")]), null);
  assert.equal(handoffEntries(read, null, [input("10")]), null);
  // The worker gets what the World stored, not the sender's own objects.
  const written = [input("10")];
  handoffEntries(read, 9, written)[1].entry.changed = true;
  assert.equal(written[0].entry.changed, undefined);
});

// A World durability that tells `onList(params)` of each log listing and
// `onCreate(kind)` of each entry written.
function watchingLog(base, { onList = () => {}, onCreate = () => {} } = {}) {
  return {
    ...base,
    world: async () => {
      const world = await base.world();
      const list = world.events.list.bind(world.events);
      const create = world.events.create.bind(world.events);
      const events = Object.assign(Object.create(world.events), {
        list(params, ...rest) {
          onList(params);
          return list(params, ...rest);
        },
        create(runId, event, ...rest) {
          if (event?.eventType === "step_created") {
            try { onCreate(JSON.parse(decoder.decode(event.eventData.input)).k); } catch {}
          }
          return create(runId, event, ...rest);
        },
      });
      return Object.assign(Object.create(world), { events });
    },
  };
}

async function untilIdle(agent) {
  const internals = agent[Symbol.for("libfx.durableInternals")];
  for (let tries = 0; internals.liveWorkers() > 0; tries += 1) {
    assert.ok(tries < 200, "the worker never let go");
    await sleep(10);
  }
}

if (durabilityKind !== "memory") {
  test("a server reads again only what landed in a session's log since it last read it, and sees what a fresh server sees", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-log-view-"));
    dirs.push(dir);
    const lists = [];
    const agent = createAgent({ durability: watchingLog(await durabilityAt(dir), { onList: (params) => lists.push(params) }) });
    const session = agent.session();
    for (const input of ["rho", "sigma", "tau", "chi"]) assert.equal((await textOf(session.prompt(input))).result.stopReason, "end_turn");
    await untilIdle(agent);
    const ours = await agent[Symbol.for("libfx.durableInternals")].openLog(session.id);
    // More entries than a read's first page, so a whole read lists two.
    const first = await ours.read();
    assert.ok(first.length > 10);
    // A caller that changes what a read returned changes nothing stored.
    for (const item of first) item.entry.changedByCaller = true;
    const other = createAgent({ durability: await durabilityAt(dir) });
    const theirs = await other[Symbol.for("libfx.durableInternals")].openLog(session.id);
    const fresh = async () => {
      const reader = createAgent({ durability: await durabilityAt(dir) });
      const entries = await (await reader[Symbol.for("libfx.durableInternals")].openLog(session.id)).read();
      await reader.close();
      return entries;
    };
    // Another server adds an input.
    await theirs.append({ k: "input", key: "cancel:cnl_elsewhere", type: "cancel", messageId: "cnl_elsewhere" });
    lists.length = 0;
    const cached = await ours.read();
    assert.equal(lists.length, 1, "one short page lists what landed since");
    assert.equal(lists[0].pagination.cursor, undefined);
    assert.deepEqual(cached, await fresh());
    // Then a checkpoint that covers the chain: only the entries after its
    // head are read, the input written after the head and the checkpoint.
    const { head } = foldSessionLog(await theirs.read());
    await theirs.append({ k: "checkpoint", through: head, data: "", pending: [], recent: [] });
    const after = await ours.read();
    assert.deepEqual(after, await fresh());
    assert.deepEqual(after.map(({ entry }) => entry.k), ["input", "checkpoint"]);
    // A view many entries behind reads only back to the newest checkpoint
    // among them, not every entry since the view.
    let last;
    for (let index = 0; index < 15; index += 1) {
      last = await theirs.append({ k: "input", key: `cancel:cnl_burst${index}`, type: "cancel", messageId: `cnl_burst${index}` });
    }
    await theirs.append({ k: "checkpoint", through: last, data: "", pending: [], recent: [] });
    lists.length = 0;
    const behind = await ours.read();
    assert.equal(lists.length, 1, "the read stops at the checkpoint on its first page");
    assert.deepEqual(behind, await fresh());
    assert.deepEqual(behind.map(({ entry }) => entry.k), ["checkpoint"]);
    for (const closing of [agent, other]) await closing.close();
  });

  test("a server whose listing skips a slot keeps no view past it, and reads the entry once the World shows it", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-log-gap-"));
    dirs.push(dir);
    // Slots the World's listings leave out, as a World can list a newer
    // write before an earlier one has landed.
    const hidden = new Set();
    const hiding = async () => {
      const base = await durabilityAt(dir);
      return {
        ...base,
        world: async () => {
          const world = await base.world();
          const list = world.events.list.bind(world.events);
          const events = Object.assign(Object.create(world.events), {
            async list(...args) {
              const page = await list(...args);
              const slot = (event) => Number(/_(\d{26})$/.exec(String(event.eventId))?.[1]);
              return { ...page, data: page.data.filter((event) => !hidden.has(slot(event))) };
            },
          });
          return Object.assign(Object.create(world), { events });
        },
      };
    };
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const agent = createAgent({ durability: await hiding() });
    const session = agent.session();
    for (const input of ["omicron", "psi"]) assert.equal((await textOf(session.prompt(input))).result.stopReason, "end_turn");
    await untilIdle(agent);
    const ours = await internals(agent).openLog(session.id);
    await ours.read();
    assert.ok(Number.isSafeInteger(ours.newest()));
    const other = createAgent({ durability: await durabilityAt(dir) });
    const theirs = await internals(other).openLog(session.id);
    // Another server writes three inputs, and the middle one does not list yet.
    await theirs.append({ k: "input", key: "cancel:cnl_first", type: "cancel", messageId: "cnl_first" });
    hidden.add(Number(await theirs.append({ k: "input", key: "cancel:cnl_late", type: "cancel", messageId: "cnl_late" })));
    await theirs.append({ k: "input", key: "cancel:cnl_next", type: "cancel", messageId: "cnl_next" });
    const ids = (entries) => entries.map(({ entry }) => entry.messageId);
    const gapped = await ours.read();
    assert.ok(ids(gapped).includes("cnl_first") && ids(gapped).includes("cnl_next") && !ids(gapped).includes("cnl_late"));
    assert.equal(ours.newest(), null, "a read that skipped a slot hands no worker its view");
    // A server's first, whole read keeps no view past the gap either.
    const late = createAgent({ durability: await hiding() });
    const latecomer = await internals(late).openLog(session.id);
    assert.ok(!ids(await latecomer.read()).includes("cnl_late"));
    assert.equal(latecomer.newest(), null);
    hidden.clear();
    // Nor does a whole read that did not reach the run's first event.
    hidden.add(1);
    const bottom = createAgent({ durability: await hiding() });
    const unreached = await internals(bottom).openLog(session.id);
    await unreached.read();
    assert.equal(unreached.newest(), null, "a whole read that missed the first slot keeps no view");
    hidden.clear();
    const fresh = createAgent({ durability: await durabilityAt(dir) });
    const whole = await (await internals(fresh).openLog(session.id)).read();
    assert.ok(ids(whole).includes("cnl_late"));
    for (const log of [ours, latecomer, unreached]) {
      assert.deepEqual(await log.read(), whole, "the entry is read once the World lists it");
      assert.ok(Number.isSafeInteger(log.newest()));
    }
    // The lowest of the newer writes lists late: the newer listing does not
    // reach the view, so the read is whole and keeps no view.
    hidden.add(Number(await theirs.append({ k: "input", key: "cancel:cnl_low", type: "cancel", messageId: "cnl_low" })));
    await theirs.append({ k: "input", key: "cancel:cnl_high", type: "cancel", messageId: "cnl_high" });
    assert.ok(!ids(await ours.read()).includes("cnl_low"));
    assert.equal(ours.newest(), null, "a newer listing that does not reach the view hands no worker its view");
    hidden.clear();
    assert.ok(ids(await ours.read()).includes("cnl_low"));
    // A whole read that stops at a checkpoint keeps a view, but only when its
    // listing reached that checkpoint's through.
    const through = await theirs.append({ k: "input", key: "cancel:cnl_covered", type: "cancel", messageId: "cnl_covered" });
    await theirs.append({ k: "input", key: "cancel:cnl_after", type: "cancel", messageId: "cnl_after" });
    await theirs.append({ k: "checkpoint", through, data: "", pending: [], recent: [] });
    for (let slot = 1; slot <= Number(through) + 1; slot += 1) hidden.add(slot);
    const short = createAgent({ durability: await hiding() });
    const shortLog = await internals(short).openLog(session.id);
    assert.ok(!ids(await shortLog.read()).includes("cnl_after"));
    assert.equal(shortLog.newest(), null, "a listing that ended above the checkpoint's through keeps no view");
    hidden.clear();
    const cold = createAgent({ durability: await hiding() });
    const coldLog = await internals(cold).openLog(session.id);
    const coldRead = await coldLog.read();
    assert.deepEqual(coldRead.map(({ entry }) => entry.k), ["input", "checkpoint"]);
    assert.ok(Number.isSafeInteger(coldLog.newest()), "a whole read that stopped at a checkpoint keeps a view");
    assert.deepEqual(await shortLog.read(), coldRead);
    for (const closing of [agent, other, late, bottom, fresh, short, cold]) await closing.close();
  });

  test("a write a log makes while its own read lists shows in its next read", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-log-own-write-"));
    dirs.push(dir);
    // Runs once inside the next listing, after the World answered it.
    let during = null;
    const base = await durabilityAt(dir);
    const durability = {
      ...base,
      world: async () => {
        const world = await base.world();
        const list = world.events.list.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async list(...args) {
            const page = await list(...args);
            const write = during;
            during = null;
            await write?.();
            return page;
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const agent = createAgent({ durability });
    const session = agent.session();
    for (const input of ["iota", "kappa"]) assert.equal((await textOf(session.prompt(input))).result.stopReason, "end_turn");
    await untilIdle(agent);
    const ours = await internals(agent).openLog(session.id);
    await ours.read();
    let written;
    during = async () => { written = await ours.append({ k: "note", n: 1 }); };
    const listed = await ours.read();
    assert.ok(written && !listed.some(({ cursor }) => cursor === written), "the listing was answered before the write");
    const next = await ours.read();
    assert.ok(next.some(({ cursor }) => cursor === written));
    const fresh = createAgent({ durability: await durabilityAt(dir) });
    assert.deepEqual(next, await (await internals(fresh).openLog(session.id)).read());
    for (const closing of [agent, fresh]) await closing.close();
  });
}

if (durabilityKind === "queue") {
  test("a prompt the request runs itself starts its worker from the sender's read, without reading the log again", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-"));
    dirs.push(dir);
    const ops = [];
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const agent = createAgent({ durability: watchingLog(base, { onList: () => ops.push("list"), onCreate: (kind) => ops.push(kind) }) });
    const session = agent.session();
    assert.equal((await textOf(session.prompt("upsilon"))).result.stopReason, "end_turn");
    await untilIdle(agent);
    ops.length = 0;
    assert.equal((await textOf(session.prompt("phi"))).result.stopReason, "end_turn");
    const input = ops.indexOf("input");
    const lease = ops.indexOf("lease", input);
    assert.ok(input >= 0 && lease > input, JSON.stringify(ops));
    assert.deepEqual(ops.slice(input + 1, lease), [], "nothing read or written between the input and the worker's lease");
    await agent.close();
  });

  test("a new session's first prompt the request runs itself starts its worker from the sender's read", async () => {
    for (const inBandFence of [false, true]) {
      const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-new-"));
      dirs.push(dir);
      const ops = [];
      const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000, inBandFence });
      const agent = createAgent({ durability: watchingLog(base, { onList: () => ops.push("list"), onCreate: (kind) => ops.push(kind) }) });
      const session = agent.session();
      assert.equal((await textOf(session.prompt("chi"))).result.stopReason, "end_turn");
      const input = ops.indexOf("input");
      const lease = ops.indexOf("lease", input);
      assert.ok(input >= 0 && lease > input, JSON.stringify(ops));
      assert.deepEqual(ops.slice(input + 1, lease), [], `nothing read or written between the input and the worker's lease (inBandFence ${inBandFence})`);
      await untilIdle(agent);
      // The session goes on from the log the first turn left.
      assert.equal((await textOf(session.prompt("psi"))).result.stopReason, "end_turn");
      await agent.close();
    }
  });

  test("a worker reads the log itself when another writer creates the new session's run first", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-race-"));
    dirs.push(dir);
    const ops = [];
    // Runs once, just before this agent creates the run.
    let before = null;
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const watched = watchingLog(base, { onList: () => ops.push("list"), onCreate: (kind) => ops.push(kind) });
    const durability = {
      ...watched,
      world: async () => {
        const world = await watched.world();
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async create(runId, event, ...rest) {
            if (before && event?.eventType === "run_created") {
              const write = before;
              before = null;
              await write(runId);
            }
            return create(runId, event, ...rest);
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const agent = createAgent({ durability });
    const other = createAgent({ durability: await durabilityAt(dir) });
    before = async (runId) => (await internals(other).openLog(runId)).append({ k: "note", n: 1 });
    // An id this agent did not mint, so its sender reads the log before it
    // tries to create the run, as a first prompt from another server does.
    const session = agent.session(await other.newSessionId());
    assert.equal((await textOf(session.prompt("tau"))).result.stopReason, "end_turn");
    assert.equal(before, null, "the other writer created the run");
    const input = ops.indexOf("input");
    const lease = ops.indexOf("lease", input);
    assert.ok(input >= 0 && lease > input, JSON.stringify(ops));
    assert.ok(ops.slice(input + 1, lease).includes("list"), "the worker read the log before its lease");
    for (const closing of [agent, other]) await closing.close();
  });

  test("a first prompt on an id another server minted starts its worker from the sender's read once its sender creates the run", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-unminted-"));
    dirs.push(dir);
    const ops = [];
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const agent = createAgent({ durability: watchingLog(base, { onList: () => ops.push("list"), onCreate: (kind) => ops.push(kind) }) });
    const other = createAgent({ durability: await durabilityAt(dir) });
    // Not minted here: the sender reads the missing run first, then creates it.
    const session = agent.session(await other.newSessionId());
    assert.equal((await textOf(session.prompt("upsilon"))).result.stopReason, "end_turn");
    const input = ops.indexOf("input");
    const lease = ops.indexOf("lease", input);
    assert.ok(input >= 0 && ops.indexOf("list") < input && lease > input, JSON.stringify(ops));
    assert.deepEqual(ops.slice(input + 1, lease), [], "the worker took the sender's read of the run it created");
    for (const closing of [agent, other]) await closing.close();
  });

  test("a new chat's first lease is written in-band where the World fences in-band writes", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fresh-inband-"));
    dirs.push(dir);
    const leases = [];
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000, inBandFence: true });
    const durability = {
      ...base,
      world: async () => {
        const world = await base.world();
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          create(runId, event, params, ...rest) {
            if (event?.eventType === "step_created") {
              try { if (JSON.parse(decoder.decode(event.eventData.input)).k === "lease") leases.push(params?.inBand === true); } catch {}
            }
            return create(runId, event, params, ...rest);
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const agent = createAgent({ durability });
    assert.equal((await textOf(agent.session().prompt("phi"))).result.stopReason, "end_turn");
    assert.ok(leases.length > 0, "the turn took a lease");
    assert.equal(leases[0], true, "the first lease was written in-band");
    await agent.close();
  });

  test("a creation event that does not land at the very next slot leaves the worker to read the log itself", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-skip-"));
    dirs.push(dir);
    const ops = [];
    let raced = false;
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const other = createAgent({ durability: await durabilityAt(dir) });
    const id = await other.newSessionId();
    const otherLog = await internals(other).openLog(id);
    const watched = watchingLog(base, { onList: () => ops.push("list"), onCreate: (kind) => ops.push(kind) });
    const durability = {
      ...watched,
      world: async () => {
        const world = await watched.world();
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async create(runId, event, ...rest) {
            if (!raced && runId === id && event?.eventType === "run_started") {
              raced = true;
              // Another server's entries land after the run is created, then
              // the World answers this run_started with an event two slots on,
              // past them.
              await create(runId, event, ...rest).catch(() => {});
              await otherLog.append({ k: "note", n: 1 });
              await otherLog.append({ k: "note", n: 2 });
              const listed = (await world.events.list({ runId, pagination: { limit: 100 } })).data;
              const newest = Math.max(...listed.map((event) => Number(/(\d{26})$/.exec(event.eventId)[1])));
              return { event: { eventId: `evnt_${String(newest).padStart(26, "0")}` } };
            }
            return create(runId, event, ...rest);
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const agent = createAgent({ durability });
    assert.equal((await textOf(agent.session(id).prompt("omicron"))).result.stopReason, "end_turn");
    assert.ok(raced, "the run_started answer was replaced");
    const input = ops.indexOf("input");
    const lease = ops.indexOf("lease", input);
    assert.ok(input >= 0 && lease > input, JSON.stringify(ops));
    assert.ok(ops.slice(input + 1, lease).includes("list"), "the worker read the log before its lease");
    for (const closing of [agent, other]) await closing.close();
  });

  test("a worker reads the log itself when another write lands between its sender's read and the input", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-gap-"));
    dirs.push(dir);
    const ops = [];
    // Runs once, just before the next input is written.
    let before = null;
    const kindOf = (event) => {
      try { return JSON.parse(decoder.decode(event.eventData.input)).k; } catch { return null; }
    };
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const watched = watchingLog(base, { onList: () => ops.push("list"), onCreate: (kind) => ops.push(kind) });
    const durability = {
      ...watched,
      world: async () => {
        const world = await watched.world();
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async create(runId, event, ...rest) {
            if (before && event?.eventType === "step_created" && kindOf(event) === "input") {
              const write = before;
              before = null;
              await write();
            }
            return create(runId, event, ...rest);
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
    const agent = createAgent({ durability });
    const session = agent.session();
    assert.equal((await textOf(session.prompt("lambda"))).result.stopReason, "end_turn");
    await untilIdle(agent);
    const other = createAgent({ durability: await durabilityAt(dir) });
    const theirs = await internals(other).openLog(session.id);
    ops.length = 0;
    before = () => theirs.append({ k: "note", n: 1 });
    assert.equal((await textOf(session.prompt("mu"))).result.stopReason, "end_turn");
    const input = ops.indexOf("input");
    const lease = ops.indexOf("lease", input);
    assert.ok(input >= 0 && lease > input, JSON.stringify(ops));
    assert.ok(ops.slice(input + 1, lease).includes("list"), "the worker read the log before its lease");
    for (const closing of [agent, other]) await closing.close();
  });

  const entryOfEvent = (event) => {
    try { return event?.eventType === "step_created" ? JSON.parse(decoder.decode(event.eventData.input)) : null; } catch { return null; }
  };
  // A World with hooks: before(entry) runs before a write, after(entry) once
  // it landed, onList() at each listing, onQueue(payload, options) before a send.
  const hookedWorld = (base, hooks) => ({
    ...base,
    world: async () => {
      const world = await base.world();
      const list = world.events.list.bind(world.events);
      const create = world.events.create.bind(world.events);
      const queue = world.queue.bind(world);
      const events = Object.assign(Object.create(world.events), {
        async list(...args) {
          await hooks.onList?.(args[0]);
          return list(...args);
        },
        async create(runId, event, ...rest) {
          const entry = entryOfEvent(event);
          if (entry) await hooks.before?.(entry);
          const result = await create(runId, event, ...rest);
          if (entry) await hooks.after?.(entry);
          return result;
        },
      });
      return Object.assign(Object.create(world), {
        events,
        async queue(name, payload, options = {}) {
          await hooks.onQueue?.(payload, options);
          return queue(name, payload, options);
        },
      });
    },
  });
  const internalsOf = (agent) => agent[Symbol.for("libfx.durableInternals")];

  test("a prompt's worker reads the log again when a turn ran here after its sender's read, so the prompt starts once", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-handoff-stale-"));
    dirs.push(dir);
    // Runs once, at the first listing after a's release: a's worker reading
    // the log again, once it stopped running. Then the next release, b's,
    // resolves `bReleased`.
    let onRelease = null;
    let beforeList = null;
    let ranB;
    const bReleased = new Promise((resolve) => { ranB = resolve; });
    let bStored;
    const stored = new Promise((resolve) => { bStored = resolve; });
    // Resolves at the next listing, once armed.
    let listed = null;
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const durability = hookedWorld(base, {
      onList: async () => {
        const wake = listed;
        listed = null;
        wake?.();
        const run = beforeList;
        beforeList = null;
        await run?.();
      },
      // b's sender goes on from its write, to its backstop and its worker,
      // once the turn before b ran b here and its worker read the log
      // again, with nothing running.
      after: async (entry) => {
        if (entry.k === "release") {
          if (onRelease) [beforeList, onRelease] = [onRelease, null];
          else ranB();
        }
        if (entry.k === "input" && entry.messageId === "stale-b") {
          bStored();
          await bReleased;
          await new Promise((resolve) => { listed = resolve; });
        }
      },
    });
    const agent = createAgent({ durability });
    const session = agent.session();
    // a's turn ends before its release lands.
    let sent;
    const second = new Promise((resolve) => { sent = resolve; });
    // b's sender reads the log after a's worker stopped and stores b before
    // that worker reads the log again, so a's worker runs b first.
    onRelease = async () => {
      sent(textOf(session.prompt("nu", { messageId: "stale-b" })));
      await stored;
    };
    assert.equal((await textOf(session.prompt("xi", { messageId: "stale-a" }))).result.stopReason, "end_turn");
    const { text, result } = await second;
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "nu-0 nu-1 nu-2");
    await untilIdle(agent);
    assert.deepEqual(prompted.filter((id) => id === "stale-b"), ["stale-b"], "b's turn started once");
    await agent.close();
  });


  test("a sender that reads while a claim's lease is still landing does not start a turn twice", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-lease-landing-"));
    dirs.push(dir);
    let onLease = null;
    let bStored;
    const stored = new Promise((resolve) => { bStored = resolve; });
    let armedRelease = false;
    let ranB;
    const bReleased = new Promise((resolve) => { ranB = resolve; });
    let listed = null;
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const durability = hookedWorld(base, {
      onList: () => { const wake = listed; listed = null; wake?.(); },
      before: async (entry) => {
        if (entry.k === "lease" && onLease) { const run = onLease; onLease = null; await run(); }
      },
      after: (entry) => {
        if (entry.k === "input" && entry.messageId === "m2-b") bStored();
        if (entry.k === "release" && armedRelease) { armedRelease = false; ranB(); }
      },
      onQueue: async (payload, options) => {
        if (payload?.input?.messageId === "m2-b" && options.delaySeconds > 0) {
          await bReleased;
          await new Promise((resolve) => { listed = resolve; });
        }
      },
    });
    const agent = createAgent({ durability });
    const session = agent.session();
    assert.equal((await textOf(session.prompt("warm", { messageId: "m2-w" }))).result.stopReason, "end_turn");
    await untilIdle(agent);
    let sent;
    const second = new Promise((resolve) => { sent = resolve; });
    // a's claim is running, its lease not yet in the log, when b's sender
    // marks and reads; b lands before the lease does.
    onLease = async () => {
      armedRelease = true;
      sent(textOf(session.prompt("nu", { messageId: "m2-b" })));
      await stored;
    };
    const first = await textOf(session.prompt("xi", { messageId: "m2-a" }));
    assert.equal(first.result.stopReason, "end_turn");
    const { text, result } = await second;
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "nu-0 nu-1 nu-2");
    await untilIdle(agent);
    assert.deepEqual(prompted.filter((id) => id.startsWith("m2-")), ["m2-w", "m2-a", "m2-b"], "each turn started once");
    await agent.close();
  });

  test("a prompt whose turn another sender's worker ran before its own worker started starts once", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-other-sender-"));
    dirs.push(dir);
    let onBStored = null;
    const pending = [];
    const { durability: base } = await queueWorldAt(dir, {
      queueLeases: true, runInRequest: true, maxDurationMs: 60_000,
      waitUntil: (work) => pending.push(work),
    });
    const durability = hookedWorld(base, {
      // b's sender goes on from its write, to its backstop and its worker,
      // once c's worker ran b and relinquished the worker.
      after: async (entry) => {
        if (entry.k === "input" && entry.messageId === "bc-b" && onBStored) {
          const run = onBStored;
          onBStored = null;
          run();
          await cTurn;
          // The turn can finish before receive()'s finally. Only warm and c
          // have waitUntil work here: b is still held at its input write.
          await Promise.all(pending);
        }
      },
    });
    const agent = createAgent({ durability });
    const session = agent.session();
    assert.equal((await textOf(session.prompt("warm", { messageId: "bc-w" }))).result.stopReason, "end_turn");
    await Promise.all(pending);
    let cTurn;
    onBStored = () => { cTurn = textOf(session.prompt("chi", { messageId: "bc-c" })); };
    const b = await textOf(session.prompt("nu", { messageId: "bc-b" }));
    const c = await cTurn;
    assert.equal(b.text, "nu-0 nu-1 nu-2");
    assert.equal(c.text, "chi-0 chi-1 chi-2");
    await Promise.all(pending);
    assert.deepEqual(prompted.filter((id) => id.startsWith("bc-")), ["bc-w", "bc-b", "bc-c"], "each turn started once");
    await agent.close();
  });

  for (const [how, what] of [["backstop", "a backstop send"], ["input", "an input write"]]) {
    test(`${what} that fails leaves no worker held`, async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-held-fail-"));
      dirs.push(dir);
      const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
      const durability = hookedWorld(base, {
        before: (entry) => { if (how === "input" && entry.k === "input" && entry.messageId === "f-b") throw new Error("input write failed"); },
        onQueue: (payload, options) => { if (how === "backstop" && payload?.input?.messageId === "f-b" && options.delaySeconds > 0) throw new Error("backstop failed"); },
      });
      const agent = createAgent({ durability });
      const session = agent.session();
      assert.equal((await textOf(session.prompt("warm", { messageId: "f-w" }))).result.stopReason, "end_turn");
      await untilIdle(agent);
      await assert.rejects(textOf(session.prompt("nu", { messageId: "f-b" })));
      assert.equal(internalsOf(agent).liveWorkers(), 0, "no worker is left held");
      await agent.close();
    });
  }
}

// A durability whose World records each call it takes, as `[name, runId]`
// with `name` `list`, `getInfo`, `create:<eventType>`, `create:<entry
// kind>` or `queue`, and fails a call once where `faults` names it:
// `faults.add("create:input")`.
function countingWorld(base, calls, faults = new Set()) {
  const failOnce = (name, runId) => {
    calls.push([name, runId]);
    if (!faults.delete(name)) return;
    throw Object.assign(new Error("injected failure"), { status: 503, call: name });
  };
  return {
    ...base,
    world: async () => {
      const world = await base.world();
      const list = world.events.list.bind(world.events);
      const create = world.events.create.bind(world.events);
      const getInfo = world.streams.getInfo.bind(world.streams);
      const queue = world.queue.bind(world);
      const events = Object.assign(Object.create(world.events), {
        list(...args) {
          calls.push(["list", args[0]?.runId]);
          return list(...args);
        },
        async create(runId, event, ...rest) {
          let name = `create:${event?.eventType}`;
          if (event?.eventType === "step_created") {
            try { name = `create:${JSON.parse(decoder.decode(event.eventData.input)).k}`; } catch {}
          }
          failOnce(name, runId);
          return create(runId, event, ...rest);
        },
      });
      const streams = Object.assign(Object.create(world.streams), {
        getInfo(...args) {
          calls.push(["getInfo", args[0]]);
          return getInfo(...args);
        },
      });
      return Object.assign(Object.create(world), {
        events,
        streams,
        async queue(...args) {
          failOnce("queue", args[1]?.runId);
          return queue(...args);
        },
      });
    },
  };
}

// The calls for session `id`, and those up to its first queue send.
const callsOf = (calls, id) => calls.filter(([, runId]) => runId === id).map(([name]) => name);
const admission = (calls, id) => {
  const mine = callsOf(calls, id);
  return mine.slice(0, mine.indexOf("queue") + 1);
};
const reads = (names) => names.filter((name) => name === "list" || name === "getInfo").length;

if (durabilityKind !== "memory") {
  test("a new chat's first prompt, on an id this process minted, reads nothing before it is stored, retried or not", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fresh-"));
    dirs.push(dir);
    const calls = [];
    const agent = createAgent({ durability: countingWorld(await durabilityAt(dir), calls) });
    const id = await agent.newSessionId();
    const first = agent.session(id).prompt("alpha", { messageId: "turn-fresh" });
    assert.equal((await first.accepted).sessionId, id);
    assert.deepEqual(admission(calls, id), ["create:run_created", "create:run_started", "create:input", "queue"]);
    assert.equal((await first.result).stopReason, "end_turn");
    await untilIdle(agent);
    // A retry of it reads the session as before, and runs nothing again.
    const ranBefore = ran.length;
    calls.length = 0;
    const again = await agent.session(id).prompt("alpha", { messageId: "turn-fresh" }).result;
    assert.equal(again.repeated, true);
    assert.deepEqual(ran.slice(ranBefore).filter((step) => step.startsWith("turn-fresh:")), [], "the retry ran nothing");
    assert.ok(reads(callsOf(calls, id)) > 0, "the retry read the session");
    // A session the agent names itself is new as well.
    calls.length = 0;
    const own = agent.session();
    const turn = own.prompt("beta");
    await turn.accepted;
    assert.deepEqual(admission(calls, own.id), ["create:run_created", "create:run_started", "create:input", "queue"]);
    assert.equal((await turn.result).stopReason, "end_turn");
    assert.deepEqual(JSON.parse(decoder.decode(await agent.session(id).checkpoint())), ["alpha-0", "alpha-1", "alpha-2"]);
    await agent.close();
  });

  test("a prompt aborted while its run is being created stores and queues nothing, and its same-id retry runs once", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fresh-abort-"));
    dirs.push(dir);
    const calls = [];
    const counted = countingWorld(await durabilityAt(dir), calls);
    let started;
    let release;
    const holding = new Promise((resolve) => { started = resolve; });
    const released = new Promise((resolve) => { release = resolve; });
    let id;
    const durability = {
      ...counted,
      world: async () => {
        const world = await counted.world();
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async create(runId, event, ...rest) {
            if (runId === id && event?.eventType === "run_created") {
              started();
              await released;
            }
            return create(runId, event, ...rest);
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const agent = createAgent({ durability });
    try {
      id = await agent.newSessionId();
      const messageId = "turn-abort-create";
      const before = ran.length;
      const promptedBefore = prompted.length;
      const controller = new AbortController();
      const turn = agent.session(id).prompt("omicron", { messageId, signal: controller.signal });
      await holding;
      controller.abort();
      release();
      assert.equal((await turn.accepted).sessionId, id);
      assert.equal((await turn.result).stopReason, "cancelled");
      await untilIdle(agent);
      assert.deepEqual(callsOf(calls, id), ["create:run_created", "create:run_started"], "the aborted prompt wrote only the run's creation, with no input or queue send");
      assert.deepEqual(prompted.slice(promptedBefore), [], "the aborted prompt started no turn");
      assert.deepEqual(ran.slice(before), [], "the aborted prompt ran no steps");
      calls.length = 0;
      const retry = agent.session(id).prompt("omicron", { messageId });
      await retry.accepted;
      assert.ok(reads(admission(calls, id)) > 0, "the retry read the run the aborted prompt created");
      const result = await retry.result;
      assert.equal(result.stopReason, "end_turn");
      assert.notEqual(result.repeated, true, "the aborted prompt did not run the turn");
      await untilIdle(agent);
      assert.equal(callsOf(calls, id).filter((name) => name === "create:input").length, 1, "the retry stored the input once");
      assert.equal(callsOf(calls, id).filter((name) => name === "queue").length, 1, "the retry queued the input once");
      assert.deepEqual(prompted.slice(promptedBefore), [messageId], "the retry started the turn once");
      assert.deepEqual(ran.slice(before), [0, 1, 2].map((step) => `${messageId}:${step}`), "the retry ran each step once");
      assert.deepEqual(JSON.parse(decoder.decode(await agent.session(id).checkpoint())), ["omicron-0", "omicron-1", "omicron-2"]);
    } finally {
      release();
      await agent.close();
    }
  });

  test("a minted id another server prompted first is read as before, and its turn runs once", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fresh-other-"));
    dirs.push(dir);
    const calls = [];
    const agent = createAgent({ durability: countingWorld(await durabilityAt(dir), calls) });
    const other = createAgent({ durability: await durabilityAt(dir) });
    // Sequential: the other server ran the turn before this one's first prompt.
    const id = await agent.newSessionId();
    const ranBefore = ran.length;
    assert.equal((await other.session(id).prompt("gamma", { messageId: "turn-g" }).result).stopReason, "end_turn");
    await untilIdle(other);
    const mine = await agent.session(id).prompt("gamma", { messageId: "turn-g" }).result;
    assert.equal(mine.repeated, true, "the run existed, so the turn is answered from it");
    assert.ok(reads(admission(calls, id)) > 0, "the run existed, so the session was read");
    assert.deepEqual(ran.slice(ranBefore).filter((step) => step.startsWith("turn-g:")), ["turn-g:0", "turn-g:1", "turn-g:2"]);
    // Concurrent: both servers send one first prompt together.
    const both = await agent.newSessionId();
    const ranThen = ran.length;
    const results = await Promise.all([agent, other].map((each) => each.session(both).prompt("delta", { messageId: "turn-d" }).result));
    for (const result of results) assert.equal(result.stopReason, "end_turn");
    await untilIdle(agent);
    await untilIdle(other);
    assert.deepEqual(ran.slice(ranThen).filter((step) => step.startsWith("turn-d:")).sort(), ["turn-d:0", "turn-d:1", "turn-d:2"], "the turn ran once");
    assert.deepEqual(JSON.parse(decoder.decode(await agent.session(both).checkpoint())), ["delta-0", "delta-1", "delta-2"]);
    for (const closing of [agent, other]) await closing.close();
  });

  test("a run_created that lands past the first slot does not count as creating the run", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-fresh-late-"));
    dirs.push(dir);
    const calls = [];
    const counted = countingWorld(await durabilityAt(dir), calls);
    let id = null;
    // A World that answers run_created on an existing run with success, at a
    // later slot, instead of refusing it.
    const durability = {
      ...counted,
      world: async () => {
        const world = await counted.world();
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async create(runId, event, ...rest) {
            if (runId === id && event?.eventType === "run_created") {
              await create(runId, event, ...rest).catch(() => {});
              return { event: { eventId: `evnt_${String(7).padStart(26, "0")}` } };
            }
            return create(runId, event, ...rest);
          },
        });
        return Object.assign(Object.create(world), { events });
      },
    };
    const agent = createAgent({ durability });
    const other = createAgent({ durability: await durabilityAt(dir) });
    id = await agent.newSessionId();
    const ranBefore = ran.length;
    assert.equal((await other.session(id).prompt("zeta", { messageId: "turn-z" }).result).stopReason, "end_turn");
    await untilIdle(other);
    const mine = await agent.session(id).prompt("zeta", { messageId: "turn-z" }).result;
    assert.equal(mine.repeated, true, "the run existed, so the turn is answered from it");
    assert.ok(reads(admission(calls, id)) > 0, "the session was read");
    assert.deepEqual(ran.slice(ranBefore).filter((step) => step.startsWith("turn-z:")), ["turn-z:0", "turn-z:1", "turn-z:2"], "the turn ran once");
    for (const closing of [agent, other]) await closing.close();
  });

  test("a new chat's first prompt whose write fails is stored by its retry once, and queued", async () => {
    for (const fault of ["create:run_started", "create:input", "queue"]) {
      const dir = await mkdtemp(join(tmpdir(), "libfx-fresh-fail-"));
      dirs.push(dir);
      const calls = [];
      const faults = new Set([fault]);
      const base = durabilityKind === "queue"
        ? (await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000, reserveMs: 100 })).durability
        : await durabilityAt(dir);
      const agent = createAgent({ durability: countingWorld(base, calls, faults) });
      const id = await agent.newSessionId();
      const messageId = `turn-${fault.replace(/[^a-z]/g, "")}`;
      await assert.rejects(agent.session(id).prompt("eps", { messageId }).accepted, { message: "injected failure", status: 503, call: fault }, fault);
      const writes = ["create:run_created", "create:run_started", "create:input", "queue"];
      assert.deepEqual(callsOf(calls, id), writes.slice(0, writes.indexOf(fault) + 1), `${fault}: only the writes through the failed call were attempted`);
      const ranBefore = ran.length;
      calls.length = 0;
      const retry = agent.session(id).prompt("eps", { messageId });
      await retry.accepted;
      assert.ok(reads(admission(calls, id)) > 0, `${fault}: the retry read the session`);
      assert.equal(callsOf(calls, id).filter((name) => name === "queue").length, 1, `${fault}: the retry queued its message once`);
      const result = await retry.result;
      assert.equal(result.stopReason, "end_turn", fault);
      assert.notEqual(result.repeated, true, `${fault}: no earlier attempt ran it`);
      await untilIdle(agent);
      assert.deepEqual(ran.slice(ranBefore).filter((step) => step.startsWith(`${messageId}:`)), [0, 1, 2].map((step) => `${messageId}:${step}`), `${fault}: it ran once`);
      const inputs = callsOf(calls, id).filter((name) => name === "create:input").length;
      assert.equal(inputs, fault === "queue" ? 0 : 1, `${fault}: the input is stored once`);
      await agent.close();
    }
  });
}

if (durabilityKind === "queue") {
  // A durability whose World holds the backstop of each prompt a request
  // runs itself, the delayed send keyed by the prompt alone, until the test
  // lets it go or fails it.
  // It records `queued` in `calls` once the queue took the backstop, and
  // `stream` for each stream write.
  const holdingBackstops = (base, calls) => {
    const held = [];
    const cancelStored = barrier();
    let waiting = null;
    const durability = {
      ...base,
      world: async () => {
        const world = await base.world();
        const queue = world.queue.bind(world);
        const write = world.streams.write.bind(world.streams);
        const create = world.events.create.bind(world.events);
        const events = Object.assign(Object.create(world.events), {
          async create(...args) {
            const result = await create(...args);
            const event = args[1];
            const entry = event?.eventType === "step_created" ? JSON.parse(decoder.decode(event.eventData.input)) : null;
            if (entry?.k === "input" && entry.type === "cancel") cancelStored.resolve();
            return result;
          },
        });
        const streams = Object.assign(Object.create(world.streams), {
          write(runId, ...rest) {
            calls.push(["stream", runId]);
            return write(runId, ...rest);
          },
          writeMulti: undefined,
        });
        return Object.assign(Object.create(world), {
          events,
          streams,
          async queue(name, payload, options) {
            const backstop = options?.delaySeconds > 0 && options.idempotencyKey === `${payload.runId}:prompt:${payload.input?.messageId}`;
            if (!backstop) return queue(name, payload, options);
            await new Promise((resolve, reject) => {
              held.push({ release: resolve, fail: reject });
              waiting?.();
            });
            const sent = await queue(name, payload, options);
            calls.push(["queued", payload.runId]);
            return sent;
          },
        });
      },
    };
    const next = async () => {
      while (held.length === 0) await new Promise((resolve) => { waiting = resolve; });
      return held.shift();
    };
    return { durability, next, cancelStored: cancelStored.promise };
  };
  const internals = (agent) => agent[Symbol.for("libfx.durableInternals")];
  const until = async (done, what) => {
    for (let tries = 0; !(await done()); tries += 1) {
      assert.ok(tries < 300, what);
      await sleep(10);
    }
  };
  // What `calls` shows the session's own World calls wrote since `mark`.
  const writesSince = (calls, mark, id) => callsOf(calls.slice(mark), id).filter((name) => name.startsWith("create:") || name === "stream");
  const inRequestAgent = async (dir, options = {}) => {
    const calls = [];
    const { durability: base, broker } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000, ...options });
    const backstops = holdingBackstops(base, calls);
    const durability = countingWorld(backstops.durability, calls);
    return { calls, broker, backstops, durability };
  };
  const backstopOf = (broker, messageId) => broker.sent.filter((message) => message.payload?.input?.messageId === messageId);

  const barrier = () => {
    let resolve;
    const promise = new Promise((done) => { resolve = done; });
    return { promise, resolve };
  };
  const bounded = async (promise, what) => {
    let timer;
    try {
      return await Promise.race([promise, new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(what)), 1000);
      })]);
    } finally {
      clearTimeout(timer);
    }
  };

  for (const [outcome, slowOpen] of [["success", true], ["failure", true], ["success", false], ["failure", false]]) {
    test(`same-session concurrency: a backed second prompt finishes before the first backstop's ${outcome} (${slowOpen ? "opening" : "opened"} engine)`, async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-pending-first-"));
      dirs.push(dir);
      const { calls, broker, backstops, durability } = await inRequestAgent(dir);
      const opening = barrier();
      const releaseOpen = barrier();
      const releaseClose = barrier();
      const lateClosed = barrier();
      let opens = 0;
      let lateCloses = 0;
      const models = [];
      const create = createDurableAgentFactory({
        harness: () => ({
          async open(args) {
            const first = opens++ === 0;
            if (first && slowOpen) {
              opening.resolve();
              await releaseOpen.promise;
            }
            const engine = await scriptedHarness()().open(args);
            if (first && !slowOpen) opening.resolve();
            return {
              ...engine,
              prompt(input, options) {
                models.push(options.turnId);
                return engine.prompt(input, options);
              },
              async close() {
                if (first) await releaseClose.promise;
                await engine.close();
                if (first) { lateCloses += 1; lateClosed.resolve(); }
              },
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      const agent = create({ durability });
      const session = agent.session();
      const first = session.prompt("pending-first", { messageId: "pending-first" });
      let firstSettled = false;
      void first.accepted.then(() => { firstSettled = true; }, () => { firstSettled = true; });
      const firstSend = await backstops.next();
      let secondSend;
      try {
        await bounded(opening.promise, "first engine did not begin opening");
        const mark = calls.length;
        const second = session.prompt("ready-second", { messageId: "ready-second" });
        secondSend = await bounded(backstops.next(), "second backstop did not start");
        assert.deepEqual(writesSince(calls, mark, session.id), ["create:input"], "only second input stored before its own backstop");
        assert.deepEqual(models, [], "neither prompt reached a model before its own backstop");
        secondSend.release();
        await bounded(second.accepted, "second prompt not accepted");
        assert.equal((await bounded(second.result, "second prompt waited for first backstop")).stopReason, "end_turn");
        assert.deepEqual(models, ["pending-first", "ready-second"], "the backed contender drained stored inputs in canonical log order");
        assert.equal(firstSettled, false, "first acceptance still waits for its own backstop");
        assert.equal(broker.sent.length, 1, "no artificial queue retry for second prompt");
        if (outcome === "failure") {
          firstSend.fail(new Error("first backstop failed"));
          await assert.rejects(first.accepted, /first backstop failed/);
          await assert.rejects(first.result, /first backstop failed/);
        } else {
          firstSend.release();
          await bounded(first.accepted, "first prompt not accepted");
          assert.equal((await bounded(first.result, "first prompt did not resume after its backstop")).stopReason, "end_turn");
        }
        releaseOpen.resolve();
        releaseClose.resolve();
        await bounded(lateClosed.promise, "displaced early opener did not close");
        assert.equal(lateCloses, 1, "displaced engine closed exactly once");
        await bounded(agent.close(), "workers did not stop");
        assert.deepEqual(models, ["pending-first", "ready-second"], "late opener never ran a duplicate");
        assert.equal(lateCloses, 1, "agent close did not close the displaced engine twice");
        const entries = await logEntries(durability, session.id);
        const [contender] = backstopOf(broker, "ready-second");
        assert.deepEqual(entries.find((entry) => entry.k === "lease").delivery, { messageId: contender.id, attempt: 0 }, "the contender's own backstop holds the lease that drained the log");
        for (const id of models) assert.equal(entries.filter((entry) => entry.k === "record" && entry.marks?.some((mark) => mark.start === id)).length, 1, `${id}: one durable start`);
        assert.equal(internals(agent).liveWorkers(), 0, "no held workers");
      } finally {
        firstSend.release();
        secondSend?.release();
        releaseOpen.resolve();
        releaseClose.resolve();
        await agent.close();
      }
    });
  }

  test("same-session concurrency: a failing concurrent duplicate cannot revoke the original prompt's successful backstop", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-backed-duplicate-"));
    dirs.push(dir);
    const { backstops, durability } = await inRequestAgent(dir);
    const opening = barrier();
    const releaseOpen = barrier();
    const create = createDurableAgentFactory({
      harness: () => ({
        async open(args) {
          opening.resolve();
          await releaseOpen.promise;
          return scriptedHarness()().open(args);
        },
      }),
      defaultDurability: async () => memory(),
    });
    const agent = create({ durability });
    const session = agent.session();
    const mark = prompted.length;
    const first = session.prompt("backed-original", { messageId: "backed-original" });
    const firstSend = await backstops.next();
    let duplicateSend;
    try {
      await bounded(opening.promise, "first engine did not begin opening");
      firstSend.release();
      await bounded(first.accepted, "first backstop did not succeed");
      const duplicate = session.prompt("backed-original", { messageId: "backed-original" });
      duplicateSend = await bounded(backstops.next(), "duplicate backstop did not start");
      duplicateSend.fail(new Error("duplicate backstop failed"));
      await assert.rejects(duplicate.accepted, /duplicate backstop failed/);
      await assert.rejects(duplicate.result, /duplicate backstop failed/);
      releaseOpen.resolve();
      assert.equal((await bounded(first.result, "duplicate failure revoked the backed original")).stopReason, "end_turn");
      await bounded(agent.close(), "duplicate left held work");
      assert.deepEqual(prompted.slice(mark), ["backed-original"], "original started once");
      assert.equal(internals(agent).liveWorkers(), 0);
    } finally {
      firstSend.release();
      duplicateSend?.release();
      releaseOpen.resolve();
      await agent.close();
    }
  });

  // An opener's backstop can succeed in the same turn of the event loop as a
  // backed contender stops it: claim()'s race has then settled on the
  // backstop before stop() rejects giveWay. The opener must give way all the
  // same, or the contender waits out the opener's whole claim, the live claim
  // consume() must never await. Giving way, its engine asks the model
  // nothing, and the next claim, the contender's or the opener's own
  // delivery's, opens another to run both turns. Here the queue takes each
  // backstop before the test holds its answer, so the answers come back over
  // promises alone, the contender's first and the opener's `ticks`
  // microtasks later.
  for (const ticks of [0, 1, 2, 3]) {
    test(`same-session concurrency: an opener whose backstop succeeds as a backed contender stops it still gives way (${ticks} ticks apart)`, async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-displaced-race-"));
      dirs.push(dir);
      const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
      const answers = [];
      let waiting = null;
      const durability = {
        ...base,
        world: async () => {
          const world = await base.world();
          const queue = world.queue.bind(world);
          return Object.assign(Object.create(world), {
            async queue(name, payload, options) {
              const sent = await queue(name, payload, options);
              if (options?.delaySeconds > 0 && options.idempotencyKey === `${payload.runId}:prompt:${payload.input?.messageId}`) {
                await new Promise((resolve) => {
                  answers.push(resolve);
                  waiting?.();
                });
              }
              return sent;
            },
          });
        },
      };
      const nextAnswer = async () => {
        while (answers.length === 0) await new Promise((resolve) => { waiting = resolve; });
        return answers.shift();
      };
      const opening = barrier();
      // Each engine opened, in order: the turns it asked the model for, and
      // how many times it closed.
      const engines = [];
      const create = createDurableAgentFactory({
        harness: () => ({
          async open(args) {
            const record = { asked: [], closed: 0 };
            engines.push(record);
            opening.resolve();
            const engine = await scriptedHarness()().open(args);
            return {
              ...engine,
              prompt(input, options) {
                record.asked.push(options.turnId);
                return engine.prompt(input, options);
              },
              async close() {
                await engine.close();
                record.closed += 1;
              },
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      const agent = create({ durability });
      const session = agent.session();
      const first = session.prompt("racing-opener", { messageId: "racing-opener" });
      const answerFirst = await nextAnswer();
      let answerSecond;
      try {
        await bounded(opening.promise, "the opener did not begin opening its engine");
        const second = session.prompt("racing-contender", { messageId: "racing-contender" });
        answerSecond = await bounded(nextAnswer(), "the contender's backstop was not sent");
        // The contender's handoff holds the log its send read, so it reaches
        // the wait for its own backstop over resolved promises alone.
        await sleep(0);
        answerSecond();
        for (let tick = 0; tick < ticks; tick += 1) await null;
        answerFirst();
        assert.equal((await bounded(second.result, "the contender's prompt did not end")).stopReason, "end_turn");
        assert.equal((await bounded(first.result, "the opener's prompt did not end")).stopReason, "end_turn");
        await bounded(agent.close(), "workers did not stop");
        assert.deepEqual(engines.flatMap((engine) => engine.asked), ["racing-opener", "racing-contender"], "each turn started once, in log order");
        assert.deepEqual(engines[0].asked, [], "the opener gave way: the engine it opened asked the model nothing");
        assert.equal(engines[0].closed, 1, "the opener's engine closed once");
        assert.equal(internals(agent).liveWorkers(), 0, "no held workers");
      } finally {
        answerFirst();
        answerSecond?.();
        await agent.close();
      }
    });
  }

  test("same-session concurrency: a backed later prompt recovers a failed sender's stored input in log order", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-unbacked-retry-"));
    dirs.push(dir);
    const { backstops, durability } = await inRequestAgent(dir);
    const agent = createAgent({ durability });
    const session = agent.session();
    const mark = prompted.length;
    const first = session.prompt("retry-first", { messageId: "retry-first" });
    const firstSend = await backstops.next();
    let secondSend;
    let retrySend;
    try {
      firstSend.fail(new Error("first backstop failed"));
      await assert.rejects(first.accepted, /first backstop failed/);
      await assert.rejects(first.result, /first backstop failed/);
      assert.equal(internals(agent).liveWorkers(), 0, "failure holds no worker");
      const second = session.prompt("retry-second", { messageId: "retry-second" });
      secondSend = await bounded(backstops.next(), "second backstop did not start");
      secondSend.release();
      assert.equal((await bounded(second.result, "second prompt did not finish")).stopReason, "end_turn");
      assert.deepEqual(prompted.slice(mark), ["retry-first", "retry-second"], "later backed delivery recovered the earlier stored input");
      const retry = session.prompt("retry-first", { messageId: "retry-first" });
      retrySend = await bounded(backstops.next(), "retry backstop did not start");
      retrySend.release();
      assert.equal((await bounded(retry.result, "retry did not finish")).stopReason, "end_turn");
      await bounded(agent.close(), "retry left held work");
      assert.deepEqual(prompted.slice(mark), ["retry-first", "retry-second"], "retry did not repeat a recovered input");
      assert.equal(internals(agent).liveWorkers(), 0);
      const entries = await logEntries(durability, session.id);
      assert.equal(entries.filter((entry) => entry.k === "input" && entry.messageId === "retry-first").length, 1, "retry reused the stored input");
    } finally {
      firstSend.release();
      secondSend?.release();
      retrySend?.release();
      await agent.close();
    }
  });

  test("same-session concurrency: an accepted steer recovers a stored prompt after its first send failed", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-failed-steer-"));
    dirs.push(dir);
    const { backstops, durability } = await inRequestAgent(dir);
    const steered = barrier();
    const joins = [];
    const create = createDurableAgentFactory({
      harness: () => ({
        async open(args) {
          const engine = await scriptedHarness()().open(args);
          return {
            ...engine,
            prompt(input, options) {
              const turn = engine.prompt(input, options);
              return {
                ...turn,
                async steer(text, id) {
                  joins.push([options.turnId, id, text]);
                  await args.store.append({ idempotencyKey: `steer:${id}`, data: encoder.encode("{}"), marks: [{ accepted: id }, { placed: id }] });
                  steered.resolve();
                },
              };
            },
          };
        },
      }),
      defaultDurability: async () => memory(),
    });
    const agent = create({ durability });
    const session = agent.session();
    const mark = prompted.length;
    const held = holdStep("failed-steer-0");
    const first = session.prompt("failed-steer", { messageId: "failed-steer" });
    const firstSend = await backstops.next();
    try {
      firstSend.fail(new Error("first backstop failed"));
      await assert.rejects(first.accepted, /first backstop failed/);
      await assert.rejects(first.result, /first backstop failed/);
      assert.equal(internals(agent).liveWorkers(), 0, "failed send holds no worker");
      await session.steer("guidance", { messageId: "recovery-steer" });
      await bounded(steered.promise, "accepted steer was stranded behind a failed sender");
      held.release();
      await bounded(untilIdle(agent), "steer delivery did not finish");
      assert.deepEqual(prompted.slice(mark), ["failed-steer"]);
      assert.deepEqual(joins, [["failed-steer", "recovery-steer", "guidance"]]);
      const entries = await logEntries(durability, session.id);
      assert.equal(entries.filter((entry) => entry.k === "record" && entry.marks?.some((mark) => mark.start === "failed-steer")).length, 1, "recovered prompt started once");
      assert.equal(entries.filter((entry) => entry.k === "record" && entry.marks?.some((mark) => mark.end === true)).length, 1, "recovered prompt finished");
      assert.equal(entries.filter((entry) => entry.k === "record" && entry.marks?.some((mark) => mark.placed === "recovery-steer")).length, 1, "steer placed once");
    } finally {
      firstSend.release();
      held.release();
      await agent.close();
    }
  });

  test("same-session concurrency: local resume discovers a successful remote retry without its matching delivery", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-remote-retry-"));
    dirs.push(dir);
    const { backstops, durability } = await inRequestAgent(dir);
    const agent = createAgent({ durability });
    const session = agent.session();
    const mark = prompted.length;
    const first = session.prompt("remote-retry", { messageId: "remote-retry" });
    const firstSend = await backstops.next();
    const { durability: base, broker } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 60_000 });
    // Enqueue-only retry elsewhere. Its queue accepted it, but its matching
    // delivery cannot clear process-local state before this process resumes.
    const remote = createAgent({ durability: {
      ...base,
      world: async () => {
        const instance = await base.world();
        return Object.assign(Object.create(instance), {
          queue: (name, payload, options) => instance.queue(name, payload, { ...options, delaySeconds: 60 }),
        });
      },
    } });
    try {
      firstSend.fail(new Error("first backstop failed"));
      await assert.rejects(first.accepted, /first backstop failed/);
      await assert.rejects(first.result, /first backstop failed/);
      assert.equal(internals(agent).liveWorkers(), 0);
      const retry = remote.session(session.id).prompt("remote-retry", { messageId: "remote-retry" });
      await bounded(retry.accepted, "remote retry was not queued");
      assert.deepEqual(prompted.slice(mark), [], "remote retry has not been delivered");
      const resume = session.resume();
      assert.equal((await bounded(resume.result, "local resume excluded the successful remote retry")).stopReason, "end_turn");
      assert.equal((await bounded(retry.result, "remote retry did not observe recovery")).stopReason, "end_turn");
      await bounded(untilIdle(agent), "resume worker did not stop");
      const [delivery] = broker.sent;
      await bounded(internals(agent).deliver(delivery.payload.input, { messageId: delivery.id, attempt: 1 }), "matching retry delivery did not settle");
      assert.deepEqual(prompted.slice(mark), ["remote-retry"], "late matching delivery did not repeat recovery");
      const entries = await logEntries(durability, session.id);
      assert.equal(entries.filter((entry) => entry.k === "input" && entry.messageId === "remote-retry").length, 1);
      assert.equal(entries.filter((entry) => entry.k === "record" && entry.marks?.some((mark) => mark.start === "remote-retry")).length, 1);
    } finally {
      firstSend.release();
      await agent.close();
      await remote.close();
    }
  });

  for (const outcome of ["success", "failure", "abort"]) {
    test(`same-session concurrency: three prompts make progress in log order, with first ${outcome} and concurrent duplicates`, async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-ready-order-"));
      dirs.push(dir);
      const { broker, backstops, durability } = await inRequestAgent(dir);
      const opening = barrier();
      const models = [];
      let activeModels = 0;
      let concurrentModels = 0;
      const create = createDurableAgentFactory({
        harness: () => ({
          async open(args) {
            const engine = await scriptedHarness()().open(args);
            opening.resolve();
            return {
              ...engine,
              prompt(input, options) {
                assert.ok(backstopOf(broker, "order-third").length > 0, "the contender's successful backstop holds the claim that drains the log");
                models.push(options.turnId);
                activeModels += 1;
                if (activeModels > 1) concurrentModels += 1;
                const turn = engine.prompt(input, options);
                const result = turn.result.finally(() => { activeModels -= 1; });
                void result.catch(() => {});
                return { ...turn, result };
              },
            };
          },
        }),
        defaultDurability: async () => memory(),
      });
      const agent = create({ durability });
      const session = agent.session();
      const controller = new AbortController();
      const first = session.prompt("order-first", { messageId: "order-first", signal: controller.signal });
      const firstSend = await backstops.next();
      const thirdStep = holdStep("order-third-0");
      let secondSend;
      let thirdSend;
      try {
        await bounded(opening.promise, "first engine did not open");
        const second = session.prompt("order-second", { messageId: "order-second" });
        secondSend = await bounded(backstops.next(), "second send did not start");
        const third = session.prompt("order-third", { messageId: "order-third" });
        thirdSend = await bounded(backstops.next(), "third send did not start");
        if (outcome === "abort") {
          controller.abort();
          await bounded(backstops.cancelStored, "targeted cancel was not stored");
        }
        thirdSend.release();
        await bounded(thirdStep.holding, "third prompt waited for an unbacked predecessor");
        const expected = outcome === "abort" ? ["order-second", "order-third"] : ["order-first", "order-second", "order-third"];
        assert.deepEqual(models, expected, "stored inputs ran in canonical log order, skipping only the cancelled input");
        const [delivery] = backstopOf(broker, "order-third");
        const duplicates = await bounded(Promise.all(Array.from({ length: 3 }, () => internals(agent).deliver({ type: "prompt", sessionId: session.id, messageId: "order-third", agent: agent.name }, { messageId: delivery.id, attempt: 0 }))), "duplicate deliveries waited on the running turn");
        assert.ok(duplicates.every((result) => result?.timeoutSeconds > 0), "active claims still answer without awaiting their run/turn/steer dependencies");
        thirdStep.release();
        assert.equal((await bounded(third.result, "third prompt did not finish")).stopReason, "end_turn");
        secondSend.release();
        assert.equal((await bounded(second.result, "second prompt starved behind first")).stopReason, "end_turn");
        assert.deepEqual(models, expected, "second sender settling did not repeat work");
        if (outcome === "failure") {
          firstSend.fail(new Error("first backstop failed"));
          await assert.rejects(first.accepted, /first backstop failed/);
          await assert.rejects(first.result, /first backstop failed/);
        } else {
          firstSend.release();
          await bounded(first.accepted, "first prompt not accepted");
          assert.equal((await bounded(first.result, "first prompt starved after its backstop")).stopReason, outcome === "abort" ? "cancelled" : "end_turn");
        }
        await bounded(agent.close(), "workers did not stop");
        assert.deepEqual(models, expected, "each stored input started once, with no late duplicate");
        assert.equal(concurrentModels, 0, "genuine concurrent duplicate model paths remain zero");
        assert.equal(activeModels, 0, "no running model paths left");
        assert.equal(internals(agent).liveWorkers(), 0, "no held workers");
        const entries = await logEntries(durability, session.id);
        if (outcome === "abort") assert.equal(entries.filter((entry) => entry.k === "ended" && entry.messageId === "order-first").length, 1, "aborted prompt ended exactly once");
        for (const id of models) assert.equal(entries.filter((entry) => entry.k === "record" && entry.marks?.some((mark) => mark.start === id)).length, 1, `${id}: one durable start`);
      } finally {
        firstSend.release();
        secondSend?.release();
        thirdSend?.release();
        thirdStep.release();
        await agent.close();
      }
    });
  }

  test("a prompt the request runs opens its engine while its backstop is sent, and writes, shows and asks the model nothing before it is queued", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-early-engine-"));
    dirs.push(dir);
    const { calls, broker, backstops, durability } = await inRequestAgent(dir);
    const agent = createAgent({ durability });
    const session = agent.session();
    // A new chat's first prompt, and a follow-up.
    for (const input of ["omicron", "pi"]) {
      const messageId = `turn-early-${input}`;
      const openedBefore = opened.count;
      const turn = session.prompt(input, { messageId });
      let accepted = false;
      void turn.accepted.then(() => { accepted = true; }, () => {});
      const send = await backstops.next();
      const mark = calls.length;
      await until(() => opened.count > openedBefore, `${input}: the engine opened while the backstop was sent`);
      await sleep(100);
      assert.deepEqual(writesSince(calls, mark, session.id), [], `${input}: nothing written or shown before the backstop is queued`);
      assert.ok(!prompted.includes(messageId), `${input}: no model request before the backstop is queued`);
      assert.equal(accepted, false, `${input}: not accepted before the backstop is queued`);
      send.release();
      await turn.accepted;
      assert.equal((await turn.result).stopReason, "end_turn");
      const after = callsOf(calls.slice(mark), session.id);
      assert.ok(after.indexOf("queued") >= 0 && after.indexOf("queued") < after.indexOf("create:lease"), `${input}: the lease came after the backstop: ${JSON.stringify(after)}`);
      const [backstop, ...more] = backstopOf(broker, messageId);
      assert.equal(more.length, 0);
      assert.deepEqual((await internals(agent).lastLease(session.id)).delivery, { messageId: backstop.id, attempt: 0 }, `${input}: the lease names the backstop`);
      await untilIdle(agent);
    }
    await agent.close();
  });

  test("a prompt whose backstop fails rejects with nothing its early worker did stored or shown, and its retry is stored once and runs once in its request", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-early-unqueued-"));
    dirs.push(dir);
    const { calls, broker, backstops, durability } = await inRequestAgent(dir);
    const errors = [];
    const agent = createAgent({ durability, onEvent: (event) => { if (event.type === "session.error") errors.push(event); } });
    const session = agent.session();
    const messageId = "turn-unqueued";
    // An engine that takes a while to close, so a retry would find a worker
    // that had not stopped yet.
    closeDelay.ms = 200;
    try {
      const openedBefore = opened.count;
      const turn = session.prompt("rho", { messageId });
      const send = await backstops.next();
      const mark = calls.length;
      await until(() => opened.count > openedBefore, "the engine opened while the backstop was sent");
      send.fail(Object.assign(new Error("injected backstop failure"), { status: 503 }));
      await assert.rejects(turn.accepted, /injected backstop failure/);
      await assert.rejects(turn.result, /injected backstop failure/);
      assert.equal(internals(agent).liveWorkers(), 0, "the early worker stopped before the prompt failed");
      assert.deepEqual(writesSince(calls, mark, session.id), [], "nothing written or shown after the input");
      assert.ok(!prompted.includes(messageId), "no model request");
      assert.deepEqual(errors, [], "the prompt's failure is its caller's, not a session error");
      assert.deepEqual((await logEntries(durability, session.id)).map((entry) => entry.k), ["input"]);
      assert.equal(await (await internals(agent).openLog(session.id)).ui.length(), 0, "the stream holds no line");
      // The retry stores nothing again and runs the turn in its request, once.
      const ranBefore = ran.length;
      const retry = session.prompt("rho", { messageId });
      (await backstops.next()).release();
      await retry.accepted;
      assert.equal((await retry.result).stopReason, "end_turn");
      await untilIdle(agent);
      assert.deepEqual(ran.slice(ranBefore).filter((step) => step.startsWith(`${messageId}:`)), [0, 1, 2].map((step) => `${messageId}:${step}`), "it ran once");
      const entries = await logEntries(durability, session.id);
      assert.equal(entries.filter((entry) => entry.k === "input").length, 1, "the input is stored once");
      assert.equal(entries.filter((entry) => entry.k === "lease").length, 1, "one claim");
      const sent = backstopOf(broker, messageId);
      assert.equal(sent.length, 1, "only the retry's backstop reached the queue, and nothing went on later");
      assert.deepEqual(entries.find((entry) => entry.k === "lease").delivery, { messageId: sent[0].id, attempt: 0 });
      // A follow-up that finds its session running here starts nothing
      // early, so it waits for its backstop, and one that failed sends
      // nothing more.
      const busy = holdStep("upsilon-1");
      const running = session.prompt("upsilon", { messageId: "turn-busy" });
      (await backstops.next()).release();
      await busy.holding;
      const queues = () => callsOf(calls, session.id).filter((name) => name === "queue").length;
      const queuedBefore = queues();
      const follow = session.prompt("phi", { messageId: "turn-follow" });
      (await backstops.next()).fail(new Error("injected backstop failure"));
      await assert.rejects(follow.accepted, /injected backstop failure/);
      assert.equal(queues(), queuedBefore + 1, "nothing was queued after the failed backstop");
      busy.release();
      assert.equal((await running.result).stopReason, "end_turn");
      await untilIdle(agent);
    } finally {
      closeDelay.ms = 0;
    }
    await agent.close();
  });

  test("a prompt whose backstop fails while its engine is still opening rejects at once, and the engine closes once it opens", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-early-slow-open-"));
    dirs.push(dir);
    const { calls, backstops, durability } = await inRequestAgent(dir);
    const agent = createAgent({ durability });
    const session = agent.session();
    const messageId = "turn-slow-open";
    let letOpen = () => {};
    openHold.until = new Promise((resolve) => { letOpen = resolve; });
    try {
      const openedBefore = opened.count;
      const turn = session.prompt("chi", { messageId });
      const send = await backstops.next();
      const mark = calls.length;
      await until(() => opened.count > openedBefore, "the engine began to open while the backstop was sent");
      const closedBefore = closed.count;
      send.fail(new Error("injected backstop failure"));
      // The open is still held, so only a rejection that does not wait for
      // it comes in time.
      const outcome = await Promise.race([turn.accepted.then(() => "accepted", (error) => error), sleep(200).then(() => "still waiting")]);
      assert.match(String(outcome?.message ?? outcome), /injected backstop failure/, "rejected within 200 ms, while the engine was still opening");
      await assert.rejects(turn.result, /injected backstop failure/);
      assert.equal(internals(agent).liveWorkers(), 0, "the worker stopped before the prompt failed");
      assert.deepEqual(writesSince(calls, mark, session.id), [], "nothing written or shown after the input");
      assert.ok(!prompted.includes(messageId), "no model request");
      assert.deepEqual((await logEntries(durability, session.id)).map((entry) => entry.k), ["input"]);
      assert.equal(closed.count, closedBefore, "the engine has not opened yet");
      // The agent's close() waits for the late engine, which closes once it
      // opens.
      openHold.until = null;
      letOpen();
      await agent.close();
      assert.equal(closed.count, closedBefore + 1, "the late engine closed");
    } finally {
      openHold.until = null;
      letOpen();
    }
  });

  test("a prompt to another agent's session whose backstop fails rejects, and is not sent on to that agent", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-early-forward-"));
    dirs.push(dir);
    const { broker, backstops, durability } = await inRequestAgent(dir);
    const support = createTaggedAgent({ durability, name: "support", tag: "support" });
    const coding = createTaggedAgent({ durability, name: "coding", tag: "coding" });
    const session = support.session();
    const first = session.prompt("psi", { messageId: "turn-owned" });
    (await backstops.next()).release();
    assert.equal((await first.result).stopReason, "end_turn");
    await untilIdle(support);
    const turn = coding.session(session.id).prompt("omega", { messageId: "turn-forward-unqueued" });
    const send = await backstops.next();
    // Time for a worker that does not wait for the backstop to send it on.
    await sleep(100);
    send.fail(new Error("injected backstop failure"));
    await assert.rejects(turn.accepted, /injected backstop failure/);
    await assert.rejects(turn.result, /injected backstop failure/);
    assert.deepEqual(broker.sent.filter((message) => message.key?.endsWith(":to:support")).map((message) => message.key), [], "nothing was sent on to support");
    await support.close();
    await coding.close();
  });

  // Each stream's first read is slower than readLines' quiet spell, so the
  // read of the cancel's outcome waits for its line, bounded by `bounded`.
  test("a backed cancel displaces a pending opener and ends the stored prompt once without a model request", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-early-abort-"));
    dirs.push(dir);
    const { broker, backstops, durability } = await inRequestAgent(dir);
    const agent = createAgent({ durability: slowFirstRead(durability, slowStartMs) });
    const session = agent.session();
    const messageId = "turn-early-abort";
    const controller = new AbortController();
    const openedBefore = opened.count;
    const turn = session.prompt("sigma", { messageId, signal: controller.signal });
    let accepted = false;
    void turn.accepted.then(() => { accepted = true; }, () => {});
    const send = await backstops.next();
    try {
      await until(() => opened.count > openedBefore, "the engine opened while the backstop was sent");
      controller.abort();
      await until(async () => (await logEntries(durability, session.id)).some((entry) => entry.k === "ended" && entry.messageId === messageId), "the backed cancel did not finish the stored prompt");
      const lines = await bounded(readLines(session.stream(0), 1, 30_000), "cancel outcome was not shown before the prompt's backstop");
      assert.deepEqual(lines.map((line) => line.stopReason), ["cancelled"]);
      assert.equal(accepted, false, "prompt acceptance still waits for its own send");
      assert.ok(!prompted.includes(messageId), "cancelled input made no model request");
      send.release();
      await turn.accepted;
      assert.equal((await bounded(turn.result, "cancelled prompt viewer did not settle")).stopReason, "cancelled");
      await untilIdle(agent);
      // Every line is written once the agent is idle; the quiet spell only
      // has to outlast the slow first read, and still sees a second turn_end.
      const allLines = await readLines(session.stream(0), 32, 2 * slowStartMs);
      assert.deepEqual(allLines.filter((line) => line.type === "turn_end").map((line) => line.stopReason), ["cancelled"], "the turn ended once, cancelled");
      const entries = await logEntries(durability, session.id);
      assert.equal(entries.filter((entry) => entry.k === "input" && entry.type === "prompt").length, 1);
      const cancel = broker.sent.find((message) => message.payload?.input?.type === "cancel");
      assert.deepEqual(entries.find((entry) => entry.k === "lease").delivery, { messageId: cancel.id, attempt: 1 }, "the cancel's successful delivery holds the recovery lease");
    } finally {
      send.release();
      await agent.close();
    }
  });

  test("an early-opened request's lease names its backstop, whose delivery takes the turn over once the request's process died", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-early-recover-"));
    dirs.push(dir);
    const { calls, broker, backstops, durability } = await inRequestAgent(dir, { maxDurationMs: 600_000 });
    const fenced = [];
    const first = createAgent({ durability, onEvent: (event) => { if (event.type === "session.fenced") fenced.push(event); } });
    // Another process on the same store, whose queue hands it the backstop.
    const { durability: elsewhere, broker: theirs } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000 });
    const second = createAgent({ durability: elsewhere });
    await second.newSessionId();
    const messageId = "turn-early-recover";
    const held = holdStep("tau-1");
    const session = first.session();
    const openedBefore = opened.count;
    const before = ran.length;
    const turn = session.prompt("tau", { messageId });
    const send = await backstops.next();
    const mark = calls.length;
    await until(() => opened.count > openedBefore, "the engine opened while the backstop was sent");
    assert.deepEqual(writesSince(calls, mark, session.id), [], "no lease before the backstop is queued");
    send.release();
    await held.holding;
    const [backstop] = backstopOf(broker, messageId);
    assert.deepEqual((await internals(first).lastLease(session.id)).delivery, { messageId: backstop.id, attempt: 0 }, "the lease names the backstop");
    // The request's process dies mid-step; the queue hands the backstop on.
    const holders = globalThis[Symbol.for("libfx.liveHolders")];
    for (const holder of [...holders]) holders.delete(holder);
    holds.delete("tau-1");
    theirs.adopt(backstop);
    await until(() => ran.slice(before).filter((step) => step.startsWith(`${messageId}:`)).length === 3, "the backstop's delivery continued the turn");
    assert.deepEqual(ran.slice(before).filter((step) => step.startsWith(`${messageId}:`)), [0, 1, 2].map((step) => `${messageId}:${step}`), "each step ran once");
    held.release();
    await turn.result.catch(() => {});
    await until(() => fenced.length > 0, "the replaced worker stopped at its next write");
    const lines = await readLines(second.session(session.id).stream(0), 32);
    assert.equal(lines.filter((line) => line.type === "turn_end").length, 1, "the turn ended once");
    for (const closing of [first, second]) await closing.close();
  });
}

// A World whose read from line 1 hands over its first chunk cut inside the
// first multi-byte character after that line, so a reader that falls back to
// the start still holds the character's first byte when it does.
function cutAfterLineOne(lines) {
  const bytesFrom = (line) => encoder.encode(lines.slice(line).join(""));
  return {
    createRunId: () => "01TESTRUN00000000000000000",
    createQueueHandler: () => async () => {},
    queue: async () => ({ messageId: "m1" }),
    streams: {
      async get(_runId, _stream, from = 0) {
        const full = bytesFrom(from);
        const cut = from === 1 ? full.indexOf(0xc3) + 1 : full.length;
        return new ReadableStream({
          start(controller) {
            controller.enqueue(full.subarray(0, cut));
            if (cut < full.length) controller.enqueue(full.subarray(cut));
            controller.close();
          },
        });
      },
    },
  };
}

test("stream(cursor) after a line with no epoch reads from the start with its own decoder", async () => {
  const lines = [
    { type: "turn_start", messageId: "t1", epoch: 5 },
    { type: "legacy_note", messageId: "t1" },
    { type: "text_delta", messageId: "t1", epoch: 1, delta: "STALE_é" },
    { type: "text_delta", messageId: "t1", epoch: 5, delta: "CURRENT_é" },
  ].map((line) => JSON.stringify(line) + "\n");
  const agent = createDurableAgentFactory({
    harness: () => ({ open: async () => { throw new Error("unused"); } }),
    defaultDurability: () => world(cutAfterLineOne(lines)),
  })();
  try {
    const session = agent.session("wrun_01TESTRUN00000000000000000");
    const fromStart = (await readLines(session.stream(0), 8, 100)).filter((event) => event.cursor > 2);
    const fromTwo = await readLines(session.stream(2), 8, 100);
    assert.deepEqual(fromTwo, fromStart, "a reconnect at cursor 2 shows what a read from the start shows after it");
    assert.deepEqual(fromTwo.map((event) => event.delta), ["CURRENT_é"], "line 0 sets the rank, so the stale line stays hidden");
  } finally {
    await agent.close();
  }
});

// A World whose reads hand over part of a line and then wait, and that
// records each read it opens and each one a reader cancels.
function holdingWorld() {
  const opened = [];
  const cancelled = [];
  return {
    opened,
    cancelled,
    world: {
      createRunId: () => "01TESTRUN00000000000000000",
      createQueueHandler: () => async () => {},
      queue: async () => ({ messageId: "m1" }),
      streams: {
        async get(_runId, _stream, from = 0) {
          opened.push(from);
          return new ReadableStream({
            start(controller) { controller.enqueue(encoder.encode('{"type":"legacy_note"')); },
            cancel() { cancelled.push(from); },
          });
        },
      },
    },
  };
}

test("cancelling stream(cursor) while it reads the cursor's line cancels that read and opens no other", async () => {
  const held = holdingWorld();
  const agent = createDurableAgentFactory({
    harness: () => ({ open: async () => { throw new Error("unused"); } }),
    defaultDurability: () => world(held.world),
  })();
  try {
    const reader = agent.session("wrun_01TESTRUN00000000000000000").stream(2).getReader();
    const pending = reader.read();
    for (let turn = 0; turn < 50 && held.opened.length === 0; turn += 1) await new Promise((resolve) => setImmediate(resolve));
    assert.deepEqual(held.opened, [1], "the read starts at the cursor's own line");
    await reader.cancel();
    assert.deepEqual(await pending, { value: undefined, done: true });
    for (let turn = 0; turn < 20; turn += 1) await new Promise((resolve) => setImmediate(resolve));
    assert.deepEqual(held.cancelled, [1], "the cancel reaches the read of the cursor's line");
    assert.deepEqual(held.opened, [1], "no read from the start opens after the cancel");
  } finally {
    await agent.close();
  }
});

// A World whose reads open only when the test lets them, and that records
// each read it opens and each one a reader cancels.
function gatedWorld() {
  const opened = [];
  const cancelled = [];
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  return {
    opened,
    cancelled,
    release: () => release(),
    world: {
      createRunId: () => "01TESTRUN00000000000000000",
      createQueueHandler: () => async () => {},
      queue: async () => ({ messageId: "m1" }),
      streams: {
        async get(_runId, _stream, from = 0) {
          await gate;
          opened.push(from);
          return new ReadableStream({
            start(controller) { controller.enqueue(encoder.encode('{"type":"legacy_note"')); },
            cancel() { cancelled.push(from); },
          });
        },
      },
    },
  };
}

const settle = async (turns) => { for (let turn = 0; turn < turns; turn += 1) await new Promise((resolve) => setImmediate(resolve)); };

test("cancelling a stream while the World still opens its read cancels the read once it opens", async () => {
  const gated = gatedWorld();
  const agent = createDurableAgentFactory({
    harness: () => ({ open: async () => { throw new Error("unused"); } }),
    defaultDurability: () => world(gated.world),
  })();
  try {
    const reader = agent.session("wrun_01TESTRUN00000000000000000").stream(0).getReader();
    const pending = reader.read();
    await settle(20);
    await reader.cancel();
    assert.deepEqual(await pending, { value: undefined, done: true });
    gated.release();
    await settle(20);
    assert.deepEqual(gated.cancelled, gated.opened, "each read that opens after the cancel is cancelled");
  } finally {
    await agent.close();
  }
});

// Builds memory()'s read of a session's UI lines and keeps each of the
// stream's own pulls and what they enqueue, so a test can see whether a pull
// ends after a cancel.
async function memoryUiRead(id, from) {
  const backend = memory().create();
  const log = await backend.session(id);
  const Real = globalThis.ReadableStream;
  const pulls = [];
  const enqueued = [];
  globalThis.ReadableStream = class extends Real {
    constructor(underlying, strategy) {
      super({
        ...underlying,
        pull(controller) {
          const pulling = underlying.pull({ enqueue: (chunk) => { enqueued.push(chunk); controller.enqueue(chunk); } });
          pulls.push(pulling);
          return pulling;
        },
      }, strategy);
    }
  };
  let stream;
  try {
    stream = log.ui.read(from);
  } finally {
    globalThis.ReadableStream = Real;
  }
  // The stream starts, then pulls once on its own; the pull waits for a line.
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(pulls.length, 1);
  return { log, stream, pulls, enqueued };
}

const settledAfterOneTurn = (promise) => Promise.race([
  promise.then(() => "settled", () => "settled"),
  new Promise((resolve) => setImmediate(() => resolve("pending"))),
]);

test("a cancelled memory() read of UI lines ends its wait and reads nothing more", async () => {
  // A cancel while the pull waits for a line wakes the wait: the pull must end, not wait again forever.
  {
    const { stream, pulls, enqueued } = await memoryUiRead("ses_memcancel01", 0);
    await stream.cancel();
    assert.equal(await settledAfterOneTurn(pulls[0]), "settled");
    assert.deepEqual(enqueued, []);
  }
  // A line written in the same turn as the cancel must not be handed to the cancelled stream.
  {
    const { log, stream, pulls, enqueued } = await memoryUiRead("ses_memcancel02", 0);
    const cancelling = stream.cancel();
    await log.ui.write(["late"]);
    await cancelling;
    assert.equal(await settledAfterOneTurn(pulls[0]), "settled");
    assert.deepEqual(enqueued, []);
  }
});

test("a cancel at any point while stream(cursor) opens leaves no World read open", async () => {
  for (const cursor of [0, 2]) {
    for (let wait = 0; wait <= 60; wait += 1) {
      const held = holdingWorld();
      const agent = createDurableAgentFactory({
        harness: () => ({ open: async () => { throw new Error("unused"); } }),
        defaultDurability: () => world(held.world),
      })();
      try {
        const reader = agent.session("wrun_01TESTRUN00000000000000000").stream(cursor).getReader();
        const pending = reader.read();
        for (let tick = 0; tick < wait; tick += 1) await Promise.resolve();
        await reader.cancel();
        await pending;
        await settle(20);
        assert.deepEqual(held.cancelled, held.opened, `cursor ${cursor}, cancel after ${wait} microtasks`);
      } finally {
        await agent.close();
      }
    }
  }
});

// A stream that hands out one byte per read, each after a turn of the event
// loop, so a character arrives in pieces and two readers that read at once
// take turns byte by byte.
function oneByteAtATime(stream) {
  const reader = stream.getReader();
  let pending = new Uint8Array(0);
  return new ReadableStream({
    async pull(controller) {
      await new Promise((resolve) => setImmediate(resolve));
      while (pending.length === 0) {
        const { value, done } = await reader.read();
        if (done) {
          controller.close();
          return;
        }
        pending = typeof value === "string" ? encoder.encode(value) : value;
      }
      controller.enqueue(pending.subarray(0, 1));
      pending = pending.subarray(1);
    },
    cancel(reason) { return reader.cancel(reason); },
  });
}

// A durability whose World reads its streams one byte at a time. memory()
// hands a line over whole, so only a World can cut one.
function byteAtATime(durability) {
  if (typeof durability.world !== "function") return durability;
  const worldOf = durability.world;
  return {
    ...durability,
    async world() {
      const world = await worldOf();
      const streams = new Proxy(world.streams, {
        get(target, key) {
          if (key !== "get") return bound(target, key);
          return async (...args) => oneByteAtATime(await target.get(...args));
        },
      });
      return new Proxy(world, { get: (target, key) => (key === "streams" ? streams : bound(target, key)) });
    },
  };
}

function bound(target, key) {
  const value = Reflect.get(target, key);
  return typeof value === "function" ? value.bind(target) : value;
}

// Longer than readLines' default quiet spell, as a busy machine can be before
// a stream's first bytes.
const slowStartMs = 400;

// A durability whose World holds the first read of each stream for `ms`.
function slowFirstRead(durability, ms) {
  if (typeof durability.world !== "function") return durability;
  const worldOf = durability.world;
  return {
    ...durability,
    async world() {
      const world = await worldOf();
      const streams = new Proxy(world.streams, {
        get(target, key) {
          if (key !== "get") return bound(target, key);
          return async (...args) => heldFirstRead(await target.get(...args), ms);
        },
      });
      return new Proxy(world, { get: (target, key) => (key === "streams" ? streams : bound(target, key)) });
    },
  };
}

// A stream whose first read waits `ms` before it reads.
function heldFirstRead(stream, ms) {
  const reader = stream.getReader();
  let first = true;
  return new ReadableStream({
    async pull(controller) {
      if (first) {
        first = false;
        await new Promise((resolve) => setTimeout(resolve, ms));
      }
      const { value, done } = await reader.read();
      if (done) controller.close();
      else controller.enqueue(value);
    },
    cancel(reason) { return reader.cancel(reason); },
  });
}

// Whether `lines` hold the end of `turns` turns.
const turnsEnded = (turns) => (lines) => lines.filter((line) => line.type === "turn_end").length >= turns;

test("two UI streams read at once each get every character whole", async () => {
  const agent = createAgent({ durability: byteAtATime(await durabilityFor()) });
  try {
    const session = agent.session();
    const input = "héllo 😀";
    const { result } = await textOf(session.prompt(input, { messageId: "turn-utf8" }));
    assert.equal(result.stopReason, "end_turn");
    const words = [0, 1, 2].map((step) => `${input}-${step}`);
    const [first, second] = await Promise.all([readLines(session.stream(0), 16), readLines(session.stream(0), 16)]);
    assert.deepEqual(deltasOf(first).map((delta) => delta.trim()), words, "the first reader shows each word whole");
    assert.deepEqual(deltasOf(second).map((delta) => delta.trim()), words, "the second reader shows each word whole");
  } finally {
    await agent.close();
  }
});

// Each turn view reads the UI stream with its own decoder. A World that cuts a
// read at every byte, with 1-, 2-, 3- and 4-byte characters in every word, puts
// the bytes of two readers next to each other, so a decoder shared between them
// would show a replacement character. Each stream's first read waits longer
// than a quiet spell, so the stream read keeps reading until both turns end.
test("two turn views and a stream read at once each get every character whole", async () => {
  const agent = createAgent({ durability: byteAtATime(slowFirstRead(await durabilityFor(), slowStartMs)) });
  try {
    const session = agent.session();
    const inputs = ["aé€😀𘟀", "中ü🎉€é"];
    const wordsOf = (input) => [0, 1, 2].map((step) => `${input}-${step}`);
    const [one, two, lines] = await Promise.all([
      textOf(session.prompt(inputs[0], { messageId: "turn-a" })),
      textOf(session.prompt(inputs[1], { messageId: "turn-b" })),
      readLines(session.stream(0), 40, 30_000, turnsEnded(2)),
    ]);
    assert.equal(one.result.stopReason, "end_turn");
    assert.equal(one.text, wordsOf(inputs[0]).join(" "), "the first view shows each word whole");
    assert.equal(two.result.stopReason, "end_turn");
    assert.equal(two.text, wordsOf(inputs[1]).join(" "), "the second view shows each word whole");
    const deltas = deltasOf(lines).map((delta) => delta.trim());
    for (const input of inputs) {
      assert.deepEqual(deltas.filter((delta) => delta.startsWith(input)), wordsOf(input), "the stream shows each word whole");
    }
  } finally {
    await agent.close();
  }
});

// A retry of a running turn attaches to it, reading the lines after where the
// stream stands; the attached view reads where the stream stands with the
// first view and a stream reader going, all cut at every byte, and each
// stream's first read slower than a quiet spell.
test("a turn view attached to a running turn reads its rest whole, while the first view and a stream read at once", async () => {
  const agent = createAgent({ durability: byteAtATime(slowFirstRead(await durabilityFor(), slowStartMs)) });
  try {
    const session = agent.session();
    const input = "ü中😀a€";
    let started;
    const holding = new Promise((resolve) => { started = resolve; });
    let release;
    holds.set(`${input}-1`, { started: () => started(), released: new Promise((resolve) => { release = resolve; }) });
    const first = textOf(session.prompt(input, { messageId: "turn-h" }));
    await holding;
    holds.delete(`${input}-1`);
    const before = await readLines(session.stream(0), 40, 30_000, (lines) => deltasOf(lines).some((delta) => delta.trim() === `${input}-0`));
    assert.ok(deltasOf(before).map((delta) => delta.trim()).includes(`${input}-0`), "the first word is on the stream before the attach");
    const attaching = session.prompt(input, { messageId: "turn-h" });
    const attached = textOf(attaching);
    await attaching.accepted;
    release();
    const [whole, rest, lines] = await Promise.all([first, attached, readLines(session.stream(0), 40, 30_000, turnsEnded(1))]);
    assert.equal(whole.text, `${input}-0 ${input}-1 ${input}-2`, "the first view shows every word whole");
    assert.equal(rest.result.stopReason, "end_turn");
    assert.equal(rest.text, `${input}-1 ${input}-2`, "the attached view shows the words after its attach, whole");
    assert.deepEqual(deltasOf(lines).map((delta) => delta.trim()), [0, 1, 2].map((step) => `${input}-${step}`), "the stream shows every word whole");
  } finally {
    await agent.close();
  }
});

// Two retries of a turn that ended in an error read its message from the stream
// at once, and each must get the message whole.
test("two retries of a turn that ended in an error read its message whole", async () => {
  const agent = createAgent({ durability: byteAtATime(await durabilityFor()) });
  try {
    const session = agent.session();
    const failed = await textOf(session.prompt(faulting, { messageId: "turn-err" }));
    assert.equal(failed.result.stopReason, "error");
    assert.equal(failed.result.error.message, faultMessage);
    const retries = await Promise.all([0, 1].map(() => textOf(session.prompt(faulting, { messageId: "turn-err" }))));
    for (const { result } of retries) {
      assert.equal(result.stopReason, "error");
      assert.equal(result.error.message, faultMessage, "a retry reads the error message whole");
      assert.equal(result.repeated, true, "a retry of a turn that ended reports it as repeated");
    }
  } finally {
    await agent.close();
  }
});

// Terminal entry fencing: stale workers, legacy logs without anchors,
// in-band sequential writes, and mixed-version head agreement.
{
  const internalsOf = (agent) => agent[Symbol.for("libfx.durableInternals")];
  let runSeq = 0;
  const newRunId = () => {
    const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    let time = "";
    for (let rest = Date.now(), i = 0; i < 10; i += 1, rest = Math.floor(rest / 32)) time = alphabet[rest % 32] + time;
    return `wrun_${time}0000000000${String(++runSeq).padStart(6, "0")}`;
  };
  const waitUntil = async (done, what, limitMs = 5000) => {
    const end = Date.now() + limitMs;
    while (!(await done())) {
      assert.ok(Date.now() < end, `timed out waiting for ${what}`);
      await sleep(5);
    }
  };
  const mulberry32 = (seed) => {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  };
  const runStaleTerminalScenario = async (makeDurability, scenario, { rejectsBeforeLanding }) => {
    let gate = null;
    let atGate = null;
    const reached = new Promise((resolve) => { atGate = resolve; });
    const released = new Promise((resolve) => { gate = resolve; });
    let holdTarget = false;
    const targetKind = scenario === "open-fail" ? "failed"
      : scenario.startsWith("ended-") ? "ended"
      : scenario === "halted-pending" ? "ended"
      : "stopped";
    const [durability, writes] = holdWrites(
      await makeDurability(),
      (entry) => holdTarget && entry.k === targetKind,
    );
    const factory = createDurableAgentFactory({
      harness: () => ({
        async open() {
          const hasOpen = scenario === "resume-throw" || scenario === "halted-pending";
          if (scenario === "open-fail") {
            atGate();
            await released;
            throw new Error("cannot open engine");
          }
          return {
            openTurn: hasOpen ? { id: "m1" } : null,
            resume() {
              if (scenario === "resume-throw") {
                throw new Error("resume threw");
              }
              return null;
            },
            prompt(_input, { turnId }) {
              if (scenario === "prompt-throw") {
                throw new Error("prompt threw");
              }
              if (scenario === "ended-refused") {
                return scriptedTurn(async () => ({ stopReason: "refused" }), () => {});
              }
              if (scenario === "harness-stopped") {
                return scriptedTurn(async () => {
                  atGate();
                  await released;
                  throw harnessStopped(`engine died on ${turnId}`);
                }, () => {});
              }
              return scriptedTurn(async () => ({ stopReason: "end_turn" }), () => {});
            },
            settled: async () => {},
            saveCheckpoint: async () => {},
            exportCheckpoint: async () => new Uint8Array(),
            close: async () => {},
          };
        },
      }),
      defaultDurability: async () => memory(),
      name: "createTerminalFenceAgent",
    });
    const events = [];
    const agent = factory({ durability, onEvent: (event) => events.push(event) });
    const sessionId = newRunId();
    try {
      const other = await internalsOf(agent).openLog(sessionId);
      const seed = { k: "input", key: "prompt:m1", type: "prompt", messageId: "m1", agent: "default", input: "hello" };
      await other.append(seed);
      let trigger = { sessionId, type: "prompt", messageId: "m1" };
      if (scenario === "ended-cancelled") {
        await other.append({ k: "input", key: "cancel:c1", type: "cancel", messageId: "c1", target: "m1", agent: "default" });
        holdTarget = true;
      } else if (scenario === "ended-refused" || scenario === "prompt-throw" || scenario === "resume-throw") {
        holdTarget = true;
      } else if (scenario === "halted-pending") {
        // Seed an open turn stopped enough times to halt the session, plus a waiting prompt m2.
        const l0 = await other.append({ k: "lease", a: null, holder: "wkr_0", epoch: 1, expiresAt: 1, pid: 0, host: "old" });
        const r0 = await other.append({ k: "record", a: l0, key: "r0", data: "e30=", marks: [{ start: "m1" }] });
        for (let i = 0; i < 6; i += 1) await other.append({ k: "stopped", messageId: "m1" });
        await other.append({ k: "failed", messageId: "m1", error: { name: "Error", message: "already failed" } });
        await other.append({ k: "release", a: r0, holder: "wkr_0" });
        await other.append({ k: "input", key: "prompt:m2", type: "prompt", messageId: "m2", agent: "default", input: "waiting" });
        trigger = { sessionId, type: "prompt", messageId: "m2" };
        holdTarget = true;
      }
      if (scenario === "resume-throw") {
        const l0 = await other.append({ k: "lease", a: null, holder: "wkr_0", epoch: 1, expiresAt: 1, pid: 0, host: "old" });
        const r0 = await other.append({ k: "record", a: l0, key: "r0", data: "e30=", marks: [{ start: "m1" }] });
        await other.append({ k: "release", a: r0, holder: "wkr_0" });
      }
      const delivery = internalsOf(agent).deliver(trigger);
      // Wait for Worker A's lease to land, then pause it right before its terminal write.
      await waitUntil(async () => {
        const lease = await internalsOf(agent).lastLease(sessionId);
        return lease !== null && lease.holder !== "wkr_0";
      }, `${scenario}: worker A claim`);
      if (holdTarget) await writes.next();
      else await reached;
      const before = foldSessionLog(await other.read());
      const aHolder = before.lastLease.holder;
      assert.ok(aHolder && aHolder !== "wkr_0", `${scenario}: worker A holds lease`);
      const bLease = await other.append({
        k: "lease",
        a: before.head,
        holder: "wkr_b",
        epoch: before.lastEpoch + 1,
        expiresAt: Date.now() + 60_000,
        pid: 2,
        host: "other",
      });
      if (scenario === "open-fail" || scenario === "prompt-throw" || scenario === "harness-stopped") {
        await other.append({ k: "record", a: bLease, key: "b:start", data: "e30=", marks: [{ start: "m1" }] });
      }
      if (holdTarget) {
        holdTarget = false;
        writes.release();
      } else {
        gate();
      }
      const outcome = await delivery;
      assert.equal(outcome, undefined, `${scenario}: fenced worker acknowledges and stops`);
      await untilIdle(agent);
      const types = events.map((event) => event.type);
      assert.ok(types.includes("session.fenced"), `${scenario}: expected session.fenced, got ${JSON.stringify(types)}`);
      assert.ok(!types.includes("session.error"), `${scenario}: stale worker must not emit session.error, got ${JSON.stringify(events)}`);
      const uiLines = await readLines(agent.session(sessionId).stream(0), 20, 80);
      assert.equal(uiLines.filter((line) => line.type === "turn_end").length, 0, `${scenario}: stale worker emitted turn_end: ${JSON.stringify(uiLines)}`);
      const raw = await other.read();
      const after = foldSessionLog(raw);
      assert.equal(after.lastLease?.holder, "wkr_b", `${scenario}: stale worker must not release worker B's lease`);
      if (scenario === "open-fail") {
        assert.equal(after.openFailed, false, `${scenario}: stale failed must not mark live openTurn failed`);
        assert.equal(after.failed.has("m1"), false, `${scenario}: stale failed must not populate failed map`);
      } else if (scenario === "ended-cancelled" || scenario === "ended-refused") {
        assert.deepEqual(after.pending.map((item) => item.messageId), ["m1"], `${scenario}: stale ended must not consume pending m1`);
      } else if (scenario === "halted-pending") {
        assert.deepEqual(after.pending.map((item) => item.messageId), ["m2"], `${scenario}: stale ended must not consume pending m2`);
      } else {
        assert.equal(after.stops.get("m1") ?? 0, 0, `${scenario}: stale stopped must not inflate stops`);
      }
      if (rejectsBeforeLanding) {
        const afterB = raw.filter((item) => Number(item.cursor) > Number(bLease)).map((item) => item.entry.k);
        assert.equal(afterB.includes(targetKind), false, `${scenario}: refused ${targetKind} must not land after worker B's lease (${JSON.stringify(afterB)})`);
      }
    } finally {
      writes.release();
      gate?.();
      await agent.close();
    }
  };

  if (durabilityKind === "memory") {
    test("terminal entry fencing: stale worker failed, ended, and stopped writes are rejected on memory without corrupting live state", async () => {
      for (const scenario of ["open-fail", "ended-cancelled", "ended-refused", "halted-pending", "harness-stopped", "prompt-throw", "resume-throw"]) {
        await runStaleTerminalScenario(async () => memory(), scenario, { rejectsBeforeLanding: true });
      }
    });

    test("terminal entry fencing: memory append checks anchor without advancing head and keeps legacy anchorless entries", async () => {
      const durability = memory();
      const agent = createAgent({ durability });
      try {
        const log = await internalsOf(agent).openLog("ses-term-mem-direct");
        const h1 = await log.append({ k: "lease", a: null, holder: "w1", epoch: 1, expiresAt: Date.now() + 60_000 });
        await log.append({ k: "failed", a: h1, messageId: "m1", error: { name: "Error", message: "boom" } });
        await log.append({ k: "ended", a: h1, messageId: "m2" });
        await log.append({ k: "stopped", a: h1, messageId: "m3" });
        // Legacy anchorless entry still accepted without moving head.
        await log.append({ k: "stopped", messageId: "m3" });
        const h2 = await log.append({ k: "lease", a: h1, holder: "w2", epoch: 2, expiresAt: Date.now() + 60_000 });
        for (const k of ["failed", "ended", "stopped"]) {
          await assert.rejects(log.append({ k, a: h1, messageId: `stale-${k}` }), (error) => error.code === "FX_FENCED");
        }
        const entries = await log.read();
        assert.equal(entries.some(({ entry }) => entry.messageId?.startsWith("stale-")), false, "rejected entries never land");
        const folded = foldSessionLog(entries);
        assert.equal(folded.head, h2);
        assert.equal(folded.failed.has("m1"), true);
        assert.equal(folded.taken("m2"), true);
        assert.equal(folded.stops.get("m3"), 2);
      } finally {
        await agent.close();
      }
    });

    test("terminal entry fencing: legacy 0.0.21 logs without anchors are preserved and a new prompt continues cleanly", async () => {
      const saved = [
        { k: "input", key: "prompt:old-fail", type: "prompt", messageId: "old-fail", agent: "default", input: "a" },
        { k: "input", key: "prompt:old-end", type: "prompt", messageId: "old-end", agent: "default", input: "b" },
        { k: "input", key: "prompt:old-stop", type: "prompt", messageId: "old-stop", agent: "default", input: "c" },
        { k: "input", key: "prompt:old-ok", type: "prompt", messageId: "old-ok", agent: "default", input: "d" },
        { k: "lease", a: null, holder: "w_old_1", epoch: 1, expiresAt: 1 },
        // Legacy entries between two leases (no `a` field).
        { k: "failed", messageId: "old-fail", error: { name: "Error", message: "legacy fail" } },
        { k: "ended", messageId: "old-end" },
        { k: "stopped", messageId: "old-stop" },
        { k: "lease", a: "5", holder: "w_old_2", epoch: 2, expiresAt: 1 },
        { k: "record", a: "9", key: "rec-ok", data: "e30=", marks: [{ start: "old-ok" }, { end: true }] },
        // Legacy entries at the tail (no `a` field).
        { k: "stopped", messageId: "old-stop" },
        { k: "failed", messageId: "tail-fail", error: { name: "Error", message: "tail" } },
        { k: "ended", messageId: "tail-end" },
        // Stale anchored entries after head 10 must be ignored.
        { k: "failed", a: "5", messageId: "old-ok", error: { name: "Error", message: "stale" } },
        { k: "ended", a: "9", messageId: "old-stop" },
        { k: "stopped", a: "5", messageId: "old-stop" },
      ].map((entry, index) => ({ cursor: String(index + 1), entry }));
      const state = foldSessionLog(saved);
      assert.equal(state.head, "10", "legacy entries must not advance head or break subsequent chained lease/record");
      assert.equal(state.lastLease?.holder, "w_old_2");
      assert.equal(state.records.length, 1);
      assert.equal(state.failed.get("old-fail")?.message, "legacy fail");
      assert.equal(state.failed.get("tail-fail")?.message, "tail");
      assert.equal(state.failed.has("old-ok"), false, "stale anchored failed is ignored");
      assert.equal(state.taken("old-fail"), true);
      assert.equal(state.taken("old-end"), true);
      assert.equal(state.taken("tail-end"), true);
      assert.equal(state.taken("old-stop"), false, "stale anchored ended is ignored");
      assert.equal(state.stops.get("old-stop"), 2, "only legacy stops count; stale anchored stop is ignored");

      // Continue a real session after legacy 0.0.21 entries without `a`.
      const agent = createAgent({ durability: memory() });
      const sessionId = "ses-legacy-continue";
      try {
        const log = await internalsOf(agent).openLog(sessionId);
        await log.append({ k: "input", key: "prompt:m-old", type: "prompt", messageId: "m-old", agent: "default", input: "old" });
        const l1 = await log.append({ k: "lease", a: null, holder: "w_old", epoch: 1, expiresAt: 1 });
        await log.append({ k: "failed", messageId: "m-old", error: { name: "Error", message: "old err" } });
        await log.append({ k: "ended", messageId: "m-old-end" });
        await log.append({ k: "stopped", messageId: "m-old-stop" });
        await log.append({ k: "release", a: l1, holder: "w_old" });
        const { text, result } = await textOf(agent.session(sessionId).prompt("gamma", { messageId: "m-new" }));
        assert.equal(result.stopReason, "end_turn");
        assert.equal(text, "gamma-0 gamma-1 gamma-2");
        await untilIdle(agent);
        const after = foldSessionLog(await log.read());
        assert.equal(after.failed.get("m-old")?.message, "old err");
        assert.equal(after.taken("m-old-end"), true);
        assert.equal(after.stops.get("m-old-stop"), 1);
        assert.equal(after.taken("m-new"), true);
      } finally {
        await agent.close();
      }
    });

    test("terminal entry fencing: takeover of an expired lease does not start early before seeing a preceding terminal entry", async () => {
      let holdLease = true;
      const [durability, writes] = holdWrites(memory(), (entry) => holdLease && entry.k === "lease" && entry.holder !== "w_expired");
      let openCount = 0;
      const factory = createDurableAgentFactory({
        harness: () => ({
          async open() {
            openCount += 1;
            throw new Error("should not open for already-failed prompt");
          },
        }),
        defaultDurability: async () => memory(),
        name: "createEarlyTakeoverAgent",
      });
      const agent = factory({ durability });
      const sessionId = "ses-term-early-takeover";
      try {
        const log = await internalsOf(agent).openLog(sessionId);
        await log.append({ k: "input", key: "prompt:m1", type: "prompt", messageId: "m1", agent: "default", input: "hi" });
        const l1 = await log.append({ k: "lease", a: null, holder: "w_expired", epoch: 1, expiresAt: 1 });
        const delivery = internalsOf(agent).deliver({ sessionId, type: "prompt", messageId: "m1" });
        await writes.next();
        assert.equal(openCount, 0, "takeover must not open harness before its lease lands");
        // Expired holder writes a valid terminal entry just before takeover's lease lands.
        await log.append({ k: "failed", a: l1, messageId: "m1", error: { name: "Error", message: "ended first" } });
        holdLease = false;
        writes.release();
        await delivery;
        await untilIdle(agent);
        assert.equal(openCount, 0, "takeover reads the log after claiming and sees the preceding failed entry");
        const after = foldSessionLog(await log.read());
        assert.equal(after.failed.get("m1")?.message, "ended first");
        assert.equal(after.lastLease, null, "takeover cleanly released its lease");
      } finally {
        writes.release();
        await agent.close();
      }
    });

    test("terminal entry fencing: fixed-seed interleaved stale and live terminal entries match reference fold across 20 seeds", async () => {
      const workers = ["w1", "w2", "w3"];
      const terminals = ["failed", "ended", "stopped"];
      const refFold = (items, legacyReader) => {
        let head = null;
        let holder = null;
        const failed = new Set();
        const taken = new Set();
        const stops = new Map();
        for (const { cursor, entry } of items) {
          if (entry.k === "lease" || entry.k === "release" || entry.k === "record") {
            if ((entry.a ?? null) !== head) continue;
            head = cursor;
            if (entry.k === "lease") holder = entry.holder;
            else if (entry.k === "release" && holder === entry.holder) holder = null;
          } else if (terminals.includes(entry.k)) {
            if (!legacyReader && entry.a !== undefined && (entry.a ?? null) !== head) continue;
            if (entry.k === "failed") { failed.add(entry.messageId); taken.add(entry.messageId); }
            else if (entry.k === "ended") taken.add(entry.messageId);
            else stops.set(entry.messageId, (stops.get(entry.messageId) ?? 0) + 1);
          }
        }
        return { head, holder, failed, taken, stops };
      };
      for (let seed = 1; seed <= 20; seed += 1) {
        const rand = mulberry32(seed);
        const pick = (list) => list[Math.floor(rand() * list.length)];
        const items = [];
        const localHead = new Map(workers.map((w) => [w, null]));
        const staleCursors = new Set();
        let nextId = 0;
        let epoch = 0;
        for (let step = 0; step < 40; step += 1) {
          const w = pick(workers);
          const cur = refFold(items, false);
          const cursor = String(items.length + 1);
          const roll = rand();
          if (roll < 0.2) {
            localHead.set(w, cur.head);
            continue;
          }
          if (roll < 0.4) {
            epoch += 1;
            const entry = { k: "lease", a: localHead.get(w), holder: w, epoch, expiresAt: 1 };
            items.push({ cursor, entry });
            if ((entry.a ?? null) === cur.head) localHead.set(w, cursor);
          } else if (roll < 0.55) {
            const entry = { k: "record", a: localHead.get(w), key: `r:${step}`, data: "e30=", marks: [] };
            items.push({ cursor, entry });
            if ((entry.a ?? null) === cur.head) localHead.set(w, cursor);
          } else if (roll < 0.65) {
            const entry = { k: "release", a: localHead.get(w), holder: w };
            items.push({ cursor, entry });
            if ((entry.a ?? null) === cur.head) localHead.set(w, cursor);
          } else if (roll < 0.9) {
            const k = pick(terminals);
            const messageId = `msg-${nextId++}`;
            const a = localHead.get(w);
            if (cur.holder !== w && (a ?? null) !== cur.head) staleCursors.add(messageId);
            items.push({ cursor, entry: { k, a, messageId, ...(k === "failed" ? { error: { name: "Error", message: "e" } } : {}) } });
          } else {
            // Legacy anchorless terminal entry.
            const k = pick(terminals);
            const messageId = `leg-${nextId++}`;
            items.push({ cursor, entry: { k, messageId, ...(k === "failed" ? { error: { name: "Error", message: "e" } } : {}) } });
          }
          const actual = foldSessionLog(items);
          const expectedNew = refFold(items, false);
          const expectedOld = refFold(items, true);
          assert.equal(actual.head, expectedNew.head, `seed ${seed} step ${step}: head mismatch`);
          assert.equal(actual.head, expectedOld.head, `seed ${seed} step ${step}: new and legacy head diverged`);
          assert.equal(actual.lastLease?.holder ?? null, expectedNew.holder, `seed ${seed} step ${step}: holder mismatch`);
          assert.equal(actual.lastLease?.holder ?? null, expectedOld.holder, `seed ${seed} step ${step}: new and legacy holder diverged`);
          assert.deepEqual([...actual.failed.keys()].sort(), [...expectedNew.failed].sort(), `seed ${seed} step ${step}: failed mismatch`);
          assert.deepEqual([...actual.stops.entries()].sort(), [...expectedNew.stops.entries()].sort(), `seed ${seed} step ${step}: stops mismatch`);
          for (const id of expectedNew.taken) assert.equal(actual.taken(id), true, `seed ${seed} step ${step}: missing taken ${id}`);
          for (const id of staleCursors) {
            assert.equal(actual.failed.has(id), false, `seed ${seed} step ${step}: stale failed ${id} applied`);
            assert.equal(actual.taken(id), false, `seed ${seed} step ${step}: stale ended ${id} applied`);
            assert.equal(actual.stops.has(id), false, `seed ${seed} step ${step}: stale stopped ${id} applied`);
          }
        }
      }
    });
  }

  if (durabilityKind === "world") {
    test("terminal entry fencing: out-of-band world rejects stale terminal writes and foldSessionLog ignores them", async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-term-oob-"));
      dirs.push(dir);
      const durability = await appWorldAt(dir);
      const agent = createAgent({ durability });
      try {
        const sessionId = newRunId();
        const first = await internalsOf(agent).openLog(sessionId);
        const second = await internalsOf(agent).openLog(sessionId);
        await first.append({ k: "input", key: "prompt:m1", type: "prompt", messageId: "m1", agent: "default", input: "hi" });
        const h1 = await first.append({ k: "lease", a: null, holder: "w1", epoch: 1, expiresAt: Date.now() + 60_000, pid: 1, host: "a" });
        const h2 = await second.append({ k: "lease", a: h1, holder: "w2", epoch: 2, expiresAt: Date.now() + 60_000, pid: 2, host: "b" });
        for (const k of ["failed", "ended", "stopped"]) {
          await assert.rejects(
            first.append({ k, a: h1, messageId: "m1", ...(k === "failed" ? { error: { name: "Error", message: "stale" } } : {}) }),
            (error) => error.code === "FX_FENCED",
            `stale ${k} must throw FX_FENCED`,
          );
        }
        const folded = foldSessionLog(await second.read());
        assert.equal(folded.head, h2);
        assert.equal(folded.failed.has("m1"), false);
        assert.deepEqual(folded.pending.map((item) => item.messageId), ["m1"]);
        assert.equal(folded.stops.size, 0);
        // Sequential terminal entries plus release from the current holder succeed without self-fencing.
        await second.append({ k: "failed", a: h2, messageId: "m-x", error: { name: "Error", message: "ok" } });
        await second.append({ k: "ended", a: h2, messageId: "m-y" });
        await second.append({ k: "release", a: h2, holder: "w2" });
        assert.equal(foldSessionLog(await first.read()).lastLease, null);
      } finally {
        await agent.close();
      }
      for (const scenario of ["open-fail", "ended-refused", "prompt-throw"]) {
        await runStaleTerminalScenario(() => durabilityFor(), scenario, { rejectsBeforeLanding: false });
      }
    });
  }

  if (durabilityKind === "queue") {
    test("terminal entry fencing: in-band world supports sequential failed, ended, stopped, and release without self-fencing and rejects stale writes before landing", async () => {
      const dir = await mkdtemp(join(tmpdir(), "libfx-term-ib-"));
      dirs.push(dir);
      const { durability, fence } = await queueWorldAt(dir, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
      const agent = createAgent({ durability });
      try {
        const sessionId = newRunId();
        const first = await internalsOf(agent).openLog(sessionId);
        const second = await internalsOf(agent).openLog(sessionId);
        assert.deepEqual(await first.read(), []);
        const h1 = await first.append({ k: "lease", a: null, holder: "w1", epoch: 1, expiresAt: Date.now() + 60_000, pid: 1, host: "a" });
        await first.append({ k: "failed", a: h1, messageId: "m1", error: { name: "Error", message: "f1" } });
        await first.append({ k: "ended", a: h1, messageId: "m2" });
        await first.append({ k: "ended", a: h1, messageId: "m3" });
        await first.append({ k: "stopped", a: h1, messageId: "m4" });
        const rel = await first.append({ k: "release", a: h1, holder: "w1" });
        const seqWrites = fence.creates
          .filter((create) => create.runId === sessionId && create.data?.eventType === "step_created")
          .map((create) => ({ k: JSON.parse(decoder.decode(create.data.eventData.input)).k, inBand: create.params?.inBand, expected: create.params?.expectedSeqInBand }));
        assert.deepEqual(
          seqWrites,
          [
            { k: "lease", inBand: true, expected: 1 },
            { k: "failed", inBand: true, expected: 2 },
            { k: "ended", inBand: true, expected: 3 },
            { k: "ended", inBand: true, expected: 4 },
            { k: "stopped", inBand: true, expected: 5 },
            { k: "release", inBand: true, expected: 6 },
          ],
          "sequential fenced writes advance expectedSeqInBand without 412 self-fencing",
        );
        // Each stale handle reads `rel` before `second` claims `h2`, so its
        // first terminal write carries `expectedSeqInBand` and is refused before landing.
        const staleHandles = new Map();
        for (const k of ["failed", "ended", "stopped"]) {
          const handle = await internalsOf(agent).openLog(sessionId);
          assert.equal(foldSessionLog(await handle.read()).head, rel);
          staleHandles.set(k, handle);
        }
        assert.equal(foldSessionLog(await second.read()).head, rel);
        const h2 = await second.append({ k: "lease", a: rel, holder: "w2", epoch: 2, expiresAt: Date.now() + 60_000, pid: 2, host: "b" });
        for (const k of ["failed", "ended", "stopped"]) {
          await assert.rejects(
            staleHandles.get(k).append({ k, a: rel, messageId: `stale-${k}` }),
            (error) => error.code === "FX_FENCED",
            `in-band stale ${k} must throw FX_FENCED`,
          );
        }
        const entries = await second.read();
        assert.equal(entries.some(({ entry }) => entry.messageId?.startsWith("stale-")), false, "in-band stale terminal entries never land");
        assert.equal(foldSessionLog(entries).head, h2);
      } finally {
        await agent.close();
      }
      const wrapWorld = (base, { onCreate, onList } = {}) => ({
        ...base,
        world: async () => {
          const w = await base.world();
          const create = w.events.create.bind(w.events);
          const list = w.events.list.bind(w.events);
          const events = Object.assign(Object.create(w.events), {
            create: (runId, data, params, ...rest) => (onCreate ? onCreate(create, runId, data, params, ...rest) : create(runId, data, params, ...rest)),
            list: (params, ...rest) => (onList ? onList(list, params, ...rest) : list(params, ...rest)),
          });
          return Object.assign(Object.create(w), { events });
        },
      });
      const stepWritesOf = (creates, sid, from = 0) => creates
        .slice(from)
        .filter((c) => c.runId === sid && c.data?.eventType === "step_created")
        .map((c) => ({ k: JSON.parse(decoder.decode(c.data.eventData.input)).k, inBand: c.params?.inBand, expected: c.params?.expectedSeqInBand }));
      // 1. Omitted `allocated` and `error.seqInBand` on a terminal write clear the
      //    cached count so the sole live worker falls back to out-of-band.
      {
        const d = await mkdtemp(join(tmpdir(), "libfx-term-ib-noalloc-"));
        dirs.push(d);
        const { durability: base, fence: f } = await queueWorldAt(d, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
        const a = createAgent({
          durability: wrapWorld(base, {
            async onCreate(create, runId, data, params, ...rest) {
              try {
                const { allocated: _a, ...res } = await create(runId, data, params, ...rest);
                return res;
              } catch (error) {
                if (error && typeof error === "object") delete error.seqInBand;
                throw error;
              }
            },
          }),
        });
        try {
          const sid = newRunId();
          const log = await internalsOf(a).openLog(sid);
          assert.deepEqual(await log.read(), []);
          const h1 = await log.append({ k: "lease", a: null, holder: "w1", epoch: 1, expiresAt: Date.now() + 60_000, pid: 1, host: "a" });
          await log.read();
          const before = f.creates.length;
          await log.append({ k: "failed", a: h1, messageId: "m1", error: { name: "Error", message: "f1" } });
          await log.append({ k: "ended", a: h1, messageId: "m2" });
          await log.append({ k: "release", a: h1, holder: "w1" });
          assert.deepEqual(stepWritesOf(f.creates, sid, before), [
            { k: "failed", inBand: true, expected: 2 },
            { k: "ended", inBand: undefined, expected: undefined },
            { k: "release", inBand: undefined, expected: undefined },
          ], "missing allocated clears inBandAt on terminal writes without self-fencing");
          assert.equal(foldSessionLog(await log.read()).lease, null);
        } finally {
          await a.close();
        }
      }
      // 2. noteSnapshot refreshes a cached head when a higher seqInBand arrives
      //    after a terminal write, and ignores lower snapshots.
      {
        const d = await mkdtemp(join(tmpdir(), "libfx-term-ib-refresh-"));
        dirs.push(d);
        const { durability: base, fence: f } = await queueWorldAt(d, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
        let staleSnap = null;
        const a1 = createAgent({ durability: wrapWorld(base) });
        const a2 = createAgent({ durability: wrapWorld(base) });
        const a3 = createAgent({
          durability: wrapWorld(base, {
            onList: async (list, params, ...rest) => {
              const page = await list(params, ...rest);
              return staleSnap ? { ...page, snapshot: staleSnap } : page;
            },
          }),
        });
        try {
          const sid = newRunId();
          const log1 = await internalsOf(a1).openLog(sid);
          const log2 = await internalsOf(a2).openLog(sid);
          const log3 = await internalsOf(a3).openLog(sid);
          assert.deepEqual(await log1.read(), []);
          const h1 = await log1.append({ k: "lease", a: null, holder: "w1", epoch: 1, expiresAt: 1, pid: 1, host: "a" });
          await log2.read();
          await log1.append({ k: "failed", a: h1, messageId: "m1", error: { name: "Error", message: "f1" } });
          await log2.read();
          const before = f.creates.length;
          const h2 = await log2.append({ k: "lease", a: h1, holder: "w2", epoch: 2, expiresAt: Date.now() + 60_000, pid: 2, host: "b" });
          assert.deepEqual(stepWritesOf(f.creates, sid, before), [
            { k: "lease", inBand: true, expected: 3 },
          ], "repeated read refreshes inBandAt on the same head after a terminal write");
          await log3.read();
          staleSnap = { seq: Number(h2), seqInBand: 2 };
          await log3.read();
          staleSnap = null;
          const beforeRel = f.creates.length;
          await log3.append({ k: "release", a: h2, holder: "w2" });
          assert.deepEqual(stepWritesOf(f.creates, sid, beforeRel), [
            { k: "release", inBand: true, expected: 4 },
          ], "older snapshot does not lower cached inBandAt");
        } finally {
          await a1.close();
          await a2.close();
          await a3.close();
        }
      }
      // 3. noteSnapshot skips snapshots whose seq predates a later fenced terminal
      //    entry, on both fresh fullRead and incremental read() via extendLogView.
      for (const incremental of [false, true]) {
        const d = await mkdtemp(join(tmpdir(), `libfx-term-ib-cover-${incremental ? "inc" : "full"}-`));
        dirs.push(d);
        const { durability: base, fence: f } = await queueWorldAt(d, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true });
        let snap = null;
        const writerAgent = createAgent({ durability: wrapWorld(base) });
        const readerAgent = createAgent({
          durability: wrapWorld(base, {
            onList: async (list, params, ...rest) => {
              const page = await list(params, ...rest);
              return snap ? { ...page, snapshot: snap } : page;
            },
          }),
        });
        try {
          const sid = newRunId();
          const writer = await internalsOf(writerAgent).openLog(sid);
          const reader = await internalsOf(readerAgent).openLog(sid);
          assert.deepEqual(await writer.read(), []);
          const h1 = await writer.append({ k: "lease", a: null, holder: "w1", epoch: 1, expiresAt: 1, pid: 1, host: "a" });
          if (incremental) {
            snap = { seq: Number(h1) - 1, seqInBand: 1 };
            assert.equal((await reader.read()).length, 1);
          }
          await writer.append({ k: "failed", a: h1, messageId: "m1", error: { name: "Error", message: "f1" } });
          snap = { seq: Number(h1), seqInBand: 2 };
          assert.equal((await reader.read()).length, 2);
          if (incremental) assert.equal((await reader.read()).length, 2);
          snap = null;
          const before = f.creates.length;
          await reader.append({ k: "lease", a: h1, holder: "w2", epoch: 2, expiresAt: Date.now() + 60_000, pid: 2, host: "b" });
          assert.deepEqual(stepWritesOf(f.creates, sid, before), [
            { k: "lease", inBand: undefined, expected: undefined },
          ], `snapshot predating terminal entry is ignored (${incremental ? "incremental" : "full"} read)`);
        } finally {
          await writerAgent.close();
          await readerAgent.close();
        }
      }
      for (const scenario of ["open-fail", "ended-refused", "prompt-throw"]) {
        await runStaleTerminalScenario(async () => {
          const d = await mkdtemp(join(tmpdir(), "libfx-term-ib-s-"));
          dirs.push(d);
          return (await queueWorldAt(d, { queueLeases: true, maxDurationMs: 600_000, inBandFence: true })).durability;
        }, scenario, { rejectsBeforeLanding: true });
      }
    });
  }
}

if (durabilityKind === "memory") {
  test("checkpoint-fence: memory rejects stale checkpoints, keeps head, and preserves legacy and seed", async () => {
    const dur = memory();
    const backend = await dur.create();
    const log = await backend.session("cp-mem");
    const c1 = await log.append({ k: "lease", a: null, holder: "h1", epoch: 1 });
    const c2 = await log.append({ k: "record", a: c1, data: "", marks: [{ start: "p1" }] });
    const state = foldSessionLog(await log.read());
    const plain = checkpointEntry(state, { through: c2, data: "bGVnYWN5", lease: { holder: "h1", epoch: 1 } });
    assert.equal("a" in plain, false, "checkpointEntry omits a when not supplied");
    const fenced = checkpointEntry(state, { through: c2, a: c2, data: "Z29vZA==", lease: { holder: "h1", epoch: 1 } });
    assert.equal(fenced.a, c2);
    const c3 = await log.append(fenced);
    assert.equal(c3, "3");
    // A checkpoint does not advance the chain head.
    const c4 = await log.append({ k: "lease", a: c2, holder: "h2", epoch: 2 });
    assert.equal(c4, "4");
    await assert.rejects(
      log.append({ k: "checkpoint", a: c2, through: c2, data: "c3RhbGU=", pending: [], recent: [], lease: { holder: "h1", epoch: 1 } }),
      (error) => error.code === "FX_FENCED",
    );
    // Legacy checkpoint without `a` remains readable and writable.
    const c5 = await log.append({ k: "checkpoint", through: c4, data: "b2xk", pending: [], recent: ["p1"], lease: { holder: "h2", epoch: 2 } });
    assert.equal(c5, "5");
    assert.equal(foldSessionLog(await log.read()).checkpoint?.data, "b2xk");
    // Seed checkpoint without `a` and with `through: null` remains readable.
    const seeded = await backend.session("cp-seed");
    await seeded.append({ k: "checkpoint", through: null, data: "c2VlZA==" });
    const seedState = foldSessionLog(await seeded.read());
    assert.equal(seedState.checkpoint?.data, "c2VlZA==");
    assert.equal(seedState.checkpoint?.through, null);
  });

  test("checkpoint-fence: foldSessionLog, extendLogView, and out-of-band world ignore stale checkpoints", async () => {
    // Slots 1 and 2 are non-log run lifecycle events (omitted from entries).
    const entries = [
      { cursor: "3", entry: { k: "lease", a: null, holder: "h1", epoch: 1 } },
      { cursor: "4", entry: { k: "record", a: "3", data: "", marks: [{ start: "p1" }, { end: true }] } },
      { cursor: "5", entry: { k: "checkpoint", a: "4", through: "4", data: "good1", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } } },
      { cursor: "6", entry: { k: "lease", a: "4", holder: "h2", epoch: 2 } },
      { cursor: "7", entry: { k: "record", a: "6", data: "", marks: [{ start: "p2" }, { end: true }] } },
      { cursor: "8", entry: { k: "checkpoint", a: "7", through: "7", data: "good2", pending: [], recent: ["p1", "p2"], lease: { holder: "h2", epoch: 2 } } },
      { cursor: "9", entry: { k: "checkpoint", a: "4", through: "4", data: "stale", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } } },
    ];
    const folded = foldSessionLog(entries);
    assert.equal(folded.checkpoint?.data, "good2");
    assert.equal(folded.lastLease?.holder, "h2");
    const extended = extendLogView({ entries: entries.slice(5, 6), through: 7 }, [entries[6]]);
    assert.ok(extended);
    assert.equal(extended.through, 7);
    assert.equal(foldSessionLog(extended.entries).checkpoint?.data, "good2");
    // A checkpoint whose `a` lies before the cached view cannot be confirmed without a full read.
    assert.equal(
      extendLogView({ entries: [{ cursor: "8", entry: { k: "input", key: "prompt:p", type: "prompt", messageId: "p" } }], through: 7 }, [
        { cursor: "9", entry: { k: "checkpoint", a: "4", through: "4", data: "unconfirmed" } },
      ]),
      null,
    );
    // A checkpoint fenced at the empty chain (`a: null`) with run_created/run_started at slots 1-2 is valid.
    assert.equal(
      foldSessionLog([{ cursor: "3", entry: { k: "checkpoint", a: null, through: "0", data: "empty" } }]).checkpoint?.data,
      "empty",
    );
    // Out-of-band World: a stale checkpoint lands, and both full and cached reads ignore it.
    const runs = new Map();
    const evId = (slot) => `evnt_${String(slot).padStart(26, "0")}`;
    const fakeWorld = {
      specVersion: 2,
      events: {
        async create(runId, data) {
          let list = runs.get(runId);
          if (!list) runs.set(runId, list = []);
          const slot = list.length + 1;
          const event = { ...data, eventId: evId(slot), runId, createdAt: new Date() };
          list.push(event);
          return { event };
        },
        async list({ runId, pagination = {} }) {
          const list = runs.get(runId);
          if (!list) throw Object.assign(new Error("not found"), { status: 404 });
          const desc = [...list].reverse();
          const start = pagination.cursor ? Number(pagination.cursor) : 0;
          const limit = pagination.limit ?? 100;
          const slice = desc.slice(start, start + limit);
          const next = start + slice.length;
          return { data: slice, hasMore: next < desc.length, cursor: next < desc.length ? String(next) : undefined };
        },
      },
      streams: { async write() {}, async get() { return new ReadableStream({ start(c) { c.close(); } }); } },
      queue: async () => ({ messageId: "m" }),
      createQueueHandler: () => async () => new Response("ok"),
    };
    const agent = createAgent({ durability: world(fakeWorld, { name: "oob" }) });
    try {
      const internals = agent[Symbol.for("libfx.durableInternals")];
      const runId = "wrun_checkpointfenceoob01";
      const logA = await internals.openLog(runId);
      const logB = await internals.openLog(runId);
      const l1 = await logA.append({ k: "lease", a: null, holder: "h1", epoch: 1 });
      const r1 = await logA.append({ k: "record", a: l1, data: "", marks: [{ start: "p1" }, { end: true }] });
      // Insert a non-log event between `r1` and `good1` so confirmation must step past it.
      await fakeWorld.events.create(runId, { eventType: "step_started", correlationId: "step_noop" });
      await logA.append({ k: "checkpoint", a: r1, through: r1, data: "good1", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } });
      const l2 = await logB.append({ k: "lease", a: r1, holder: "h2", epoch: 2 });
      const r2 = await logB.append({ k: "record", a: l2, data: "", marks: [{ start: "p2" }, { end: true }] });
      await logB.append({ k: "checkpoint", a: r2, through: r2, data: "good2", pending: [], recent: ["p1", "p2"], lease: { holder: "h2", epoch: 2 } });
      // Warm cached view before the stale checkpoint lands.
      const before = foldSessionLog(await logB.read());
      assert.equal(before.checkpoint?.data, "good2");
      // Stale worker writes a checkpoint referencing `r1`; it lands out-of-band and throws FX_FENCED.
      await assert.rejects(
        logA.append({ k: "checkpoint", a: r1, through: r1, data: "stale", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } }),
        (error) => error.code === "FX_FENCED",
      );
      // Cached incremental read ignores the stale checkpoint.
      const warm = foldSessionLog(await logB.read());
      assert.equal(warm.checkpoint?.data, "good2");
      assert.equal(warm.lastLease?.holder, "h2");
      // Cold full read (new backend, no cache) also ignores the stale checkpoint.
      const coldAgent = createAgent({ durability: world(fakeWorld, { name: "oob" }) });
      try {
        const coldLog = await coldAgent[Symbol.for("libfx.durableInternals")].openLog(runId);
        const cold = foldSessionLog(await coldLog.read());
        assert.equal(cold.checkpoint?.data, "good2");
        assert.equal(cold.lastLease?.holder, "h2");
      } finally {
        await coldAgent.close();
      }
    } finally {
      await agent.close();
    }
  });

  test("checkpoint-fence: saveCheckpoint skips rewinds, guards stale claims on a reused worker, and folds through its cursor", async () => {
    const dur = memory();
    let backendRef = null;
    const claims = [];
    let claim2Started;
    const waitClaim2 = new Promise((resolve) => { claim2Started = resolve; });
    let releaseClaim2;
    const holdClaim2 = new Promise((resolve) => { releaseClaim2 = resolve; });
    let p2Injected = false;
    let openCount = 0;
    const wrapped = {
      ...dur,
      async create() {
        const inner = await dur.create();
        backendRef = inner;
        const origSession = inner.session.bind(inner);
        inner.session = async (id) => {
          const s = await origSession(id);
          const origAppend = s.append.bind(s);
          s.append = async (entry) => {
            const cursor = await origAppend(entry);
            // Right when claim 1 releases, enqueue p2 so consume() loops and reuses the same SessionWorker for claim 2.
            if (entry.k === "release" && claims.length === 1 && !p2Injected) {
              p2Injected = true;
              await origAppend({ k: "input", key: "prompt:p2", type: "prompt", messageId: "p2", input: "second" });
            }
            return cursor;
          };
          return s;
        };
        return inner;
      },
    };
    const harness = () => ({
      async open({ store }) {
        await store.load();
        const index = ++openCount;
        const record = { store, cursors: [] };
        claims.push(record);
        return {
          prompt(input, { turnId }) {
            const result = (async () => {
              if (index === 1) {
                const { cursor: r1 } = await store.append({ idempotencyKey: "k1", data: encoder.encode("1"), marks: [{ start: turnId }] });
                const { cursor: r2 } = await store.append({ idempotencyKey: "k2", data: encoder.encode("2"), marks: [{ end: true }] });
                record.cursors.push(r1, r2);
                await store.saveCheckpoint({ through: r2, data: encoder.encode("at-r2") });
                // Backward rewind must be skipped.
                await store.saveCheckpoint({ through: r1, data: encoder.encode("rewind") });
              } else {
                const { cursor: r3 } = await store.append({ idempotencyKey: "k3", data: encoder.encode("3"), marks: [{ start: turnId }] });
                record.cursors.push(r3);
                claim2Started();
                await holdClaim2;
                await store.append({ idempotencyKey: "k4", data: encoder.encode("4"), marks: [{ end: true }] });
              }
              return { stopReason: "end_turn", usage: {} };
            })();
            return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() {} };
          },
          resume() { throw new Error("unexpected resume"); },
          get openTurn() { return null; },
          settled: async () => {},
          saveCheckpoint: async () => {},
          exportCheckpoint: async () => encoder.encode("[]"),
          close: async () => {},
        };
      },
    });
    const createCustom = createDurableAgentFactory({ harness, defaultDurability: async () => wrapped, name: "createCpGuardAgent" });
    const agent = createCustom({ durability: wrapped });
    try {
      const session = agent.session("cp-guard");
      await session.prompt("first", { messageId: "p1" }).result;
      await waitClaim2;
      // Call stale claim 1's saveCheckpoint while claim 2 is active on the same SessionWorker.
      await claims[0].store.saveCheckpoint({ through: claims[0].cursors[1], data: encoder.encode("stale-c1") });
      releaseClaim2();
      for (let tries = 0; agent[Symbol.for("libfx.durableInternals")].liveWorkers() > 0; tries += 1) {
        assert.ok(tries < 200, "worker did not finish");
        await sleep(10);
      }
      const raw = await (await backendRef.session("cp-guard")).readSince("0");
      const leases = new Map(raw.filter(({ entry }) => entry.k === "lease").map(({ entry }) => [entry.epoch, entry.holder]));
      assert.equal(leases.size, 2, "two claims ran");
      assert.notEqual(leases.get(1), leases.get(2), "each claim got a distinct holder");
      const cps = raw.filter(({ entry }) => entry.k === "checkpoint");
      assert.equal(cps.length, 1, "rewind and post-release stale checkpoint were both skipped");
      assert.equal(decoder.decode(Buffer.from(cps[0].entry.data, "base64")), "at-r2");
      assert.equal(cps[0].entry.through, claims[0].cursors[1]);
      assert.equal(cps[0].entry.a, claims[0].cursors[1]);
      assert.equal(cps[0].entry.lease.epoch, 1);
      assert.equal(cps[0].entry.lease.holder, leases.get(1));
    } finally {
      await agent.close();
    }

    // Folding only through `through` preserves a pending input that starts after `through`.
    const dur2 = memory();
    let rawLog2 = null;
    let p2Cursor = null;
    let throughCursor = null;
    let startCursor = null;
    const harness2 = () => ({
      async open({ store }) {
        await store.load();
        return {
          prompt(_input, { turnId }) {
            const result = (async () => {
              if (turnId === "p1") {
                await store.append({ idempotencyKey: "s1", data: encoder.encode("1"), marks: [{ start: "p1" }] });
                p2Cursor = await rawLog2.append({
                  k: "input",
                  key: "prompt:p2",
                  type: "prompt",
                  messageId: "p2",
                  input: "next",
                  context: { tenant: "t2" },
                  settings: { mode: "strict" },
                });
                throughCursor = (await store.append({ idempotencyKey: "s2", data: encoder.encode("2"), marks: [{ end: true }] })).cursor;
                startCursor = (await store.append({ idempotencyKey: "s3", data: encoder.encode("3"), marks: [{ start: "p2" }] })).cursor;
                await store.saveCheckpoint({ through: throughCursor, data: encoder.encode("mid") });
                await store.append({ idempotencyKey: "s4", data: encoder.encode("4"), marks: [{ end: true }] });
              }
              return { stopReason: "end_turn", usage: {} };
            })();
            return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() {} };
          },
          resume() { throw new Error("unexpected resume"); },
          get openTurn() { return null; },
          settled: async () => {},
          saveCheckpoint: async () => {},
          exportCheckpoint: async () => encoder.encode("[]"),
          close: async () => {},
        };
      },
    });
    const agent2 = createDurableAgentFactory({ harness: harness2, defaultDurability: async () => dur2, name: "createCpScopeAgent" })({ durability: dur2 });
    try {
      rawLog2 = await agent2[Symbol.for("libfx.durableInternals")].openLog("cp-scope");
      await agent2.session("cp-scope").prompt("first", { messageId: "p1" }).result;
      const all = await rawLog2.readSince("0");
      const cpItem = all.find(({ entry }) => entry.k === "checkpoint");
      assert.ok(cpItem);
      assert.equal(cpItem.entry.through, throughCursor);
      assert.equal(cpItem.entry.a, startCursor);
      const kept = cpItem.entry.pending.find((item) => item.messageId === "p2");
      assert.ok(kept, "p2 stays pending in the checkpoint because it starts after through");
      assert.deepEqual(kept.context, { tenant: "t2" });
      assert.deepEqual(kept.settings, { mode: "strict" });
      // Fold from the checkpoint up through `startCursor` (before s4 ends p2).
      const prefix = all.filter(({ cursor }) => Number(cursor) > Number(throughCursor) && Number(cursor) <= Number(cpItem.cursor));
      const folded = foldSessionLog(prefix);
      assert.equal(folded.openTurn?.id, "p2");
      assert.equal(folded.openTurn?.from, Number(p2Cursor));
      assert.deepEqual(folded.openTurn?.context, { tenant: "t2" });
      assert.deepEqual(folded.openTurn?.settings, { mode: "strict" });
    } finally {
      await agent2.close();
    }
  });

  test("checkpoint-fence: maybeCheckpoint skips saving on handoff, active turn, journal failure, or close during snapshot", async () => {
    const runCase = async (mode) => {
      let lineHandler = null;
      let resolveExited;
      const exited = new Promise((resolve) => { resolveExited = resolve; });
      const attachments = new Map();
      let snapshotReqId = null;
      let promptReqId = null;
      let snapshotRequested;
      const waitSnapshot = new Promise((resolve) => { snapshotRequested = resolve; });
      let failAppend = false;
      let journalErrored;
      const waitJournalError = new Promise((resolve) => { journalErrored = resolve; });
      let saved = 0;
      const initialRecord = encoder.encode(JSON.stringify({ format: "libfx-journal-v1", events: [{ seq: 1, type: "turn_committed", turnId: "t0" }] }));
      const engine = await createFxEngine({
        apiKey: "test-key",
        model: "test/model",
        onEvent(event) {
          if (event.type === "journal.error") journalErrored();
        },
        persistence: {
          async load() { return { journal: [{ cursor: "1", data: initialRecord }], head: "1" }; },
          async append() {
            if (failAppend) throw Object.assign(new Error("fenced"), { code: "FX_FENCED" });
            return { cursor: "2" };
          },
          async saveCheckpoint() { saved += 1; },
        },
        async runtimeFactory() {
          return {
            exited,
            setLineHandler(fn) { lineHandler = fn; },
            write(raw) {
              const msg = JSON.parse(raw);
              if (msg.method === "initialize") queueMicrotask(() => lineHandler({ jsonrpc: "2.0", id: msg.id, result: {} }));
              else if (msg.method === "libfx/new") queueMicrotask(() => lineHandler({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "s1" } }));
              else if (msg.method === "libfx/journal_open") queueMicrotask(() => lineHandler({ jsonrpc: "2.0", id: msg.id, result: { turns: 1 } }));
              else if (msg.method === "libfx/snapshot") {
                snapshotReqId = msg.id;
                snapshotRequested();
              } else if (msg.method === "session/prompt") {
                promptReqId = msg.id;
              } else if (msg.method === "session/cancel") {
                const id = promptReqId;
                promptReqId = null;
                if (id !== null) queueMicrotask(() => lineHandler({ jsonrpc: "2.0", id, result: { stopReason: "cancelled" } }));
              }
            },
            writeAttachment() {},
            takeAttachment(id) {
              const v = attachments.get(id) ?? null;
              attachments.delete(id);
              return v;
            },
            discardAttachments() {},
            closeStdin() { resolveExited(0); },
            abortHostEffects() {},
            abort() { resolveExited(1); },
          };
        },
      });
      const cpPromise = engine[engineInternals].checkpoint();
      await waitSnapshot;
      attachments.set(7, new Uint8Array([1, 2, 3, 4]));
      let turn = null;
      if (mode === "handoff") {
        turn = engine.prompt("hi");
        turn.cancel({ reason: "handoff" });
      } else if (mode === "active") {
        turn = engine.prompt("hi");
      } else if (mode === "journalFailure") {
        failAppend = true;
        lineHandler({ jsonrpc: "2.0", method: "libfx/journal_append", params: { sessionId: "s1", barrier: true, events: [{ seq: 2, type: "turn_progress" }] } });
        await waitJournalError;
      } else if (mode === "closing") {
        resolveExited(0);
      }
      lineHandler({ jsonrpc: "2.0", id: snapshotReqId, result: { snapshotAttachment: 7, atSeq: 1 } });
      await cpPromise;
      if (turn) void turn.result.catch(() => {});
      await engine.close().catch(() => {});
      return saved;
    };
    assert.equal(await runCase("handoff"), 0, "handoff during snapshot skips saveCheckpoint");
    assert.equal(await runCase("active"), 0, "active turn during snapshot skips saveCheckpoint");
    assert.equal(await runCase("journalFailure"), 0, "journal failure during snapshot skips saveCheckpoint");
    assert.equal(await runCase("closing"), 0, "runtime exit during snapshot skips saveCheckpoint");
    assert.equal(await runCase("control"), 1, "unblocked snapshot still saves");
  });

  test("checkpoint-fence: legacy and fenced checkpoints interoperate in both directions", () => {
    const log = [
      { cursor: "1", entry: { k: "lease", a: null, holder: "h1", epoch: 1 } },
      { cursor: "2", entry: { k: "record", a: "1", data: "", marks: [{ start: "p1" }, { end: true }] } },
      { cursor: "3", entry: { k: "checkpoint", through: "2", data: "legacy", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } } },
      { cursor: "4", entry: { k: "lease", a: "2", holder: "h2", epoch: 2 } },
      { cursor: "5", entry: { k: "checkpoint", a: "1", through: "1", data: "stale-new", pending: [], recent: [], lease: { holder: "h1", epoch: 1 } } },
    ];
    assert.equal(foldSessionLog(log).checkpoint?.data, "legacy");
    const withNew = [
      ...log.slice(0, 4),
      { cursor: "5", entry: { k: "record", a: "4", data: "", marks: [{ start: "p2" }, { end: true }] } },
      { cursor: "6", entry: { k: "checkpoint", a: "5", through: "5", data: "new", pending: [], recent: ["p1", "p2"], lease: { holder: "h2", epoch: 2 } } },
    ];
    const newFold = foldSessionLog(withNew);
    assert.equal(newFold.checkpoint?.data, "new");
    assert.equal(newFold.head, "5");
    // A reader that strips `a` folds the new checkpoint to the exact same head and state.
    const stripped = withNew.map(({ cursor, entry }) => {
      if (entry.k !== "checkpoint") return { cursor, entry };
      const { a: _a, ...rest } = entry;
      return { cursor, entry: rest };
    });
    assert.equal(foldSessionLog(stripped).head, "5");
    assert.equal(foldSessionLog(stripped).checkpoint?.data, "new");
  });

  test("checkpoint-fence: saveCheckpoint skips appending on out-of-band World when rival already took over before read", async () => {
    const runs = new Map();
    const createdKinds = [];
    const evId = (slot) => `evnt_${String(slot).padStart(26, "0")}`;
    const fakeWorld = {
      specVersion: 2,
      events: {
        async create(runId, data) {
          let list = runs.get(runId);
          if (!list) runs.set(runId, list = []);
          const slot = list.length + 1;
          const event = { ...data, eventId: evId(slot), runId, createdAt: new Date() };
          list.push(event);
          if (data.eventType === "step_created" && data.eventData?.stepName === "fx.log") {
            createdKinds.push(JSON.parse(decoder.decode(data.eventData.input)).k);
          }
          return { event };
        },
        async list({ runId, pagination = {} }) {
          const list = runs.get(runId);
          if (!list) throw Object.assign(new Error("not found"), { status: 404 });
          const desc = [...list].reverse();
          const start = pagination.cursor ? Number(pagination.cursor) : 0;
          const limit = pagination.limit ?? 100;
          const slice = desc.slice(start, start + limit);
          const next = start + slice.length;
          return { data: slice, hasMore: next < desc.length, cursor: next < desc.length ? String(next) : undefined };
        },
      },
      streams: { async write() {}, async get() { return new ReadableStream({ start(c) { c.close(); } }); } },
      queue: async () => ({ messageId: "m" }),
      createQueueHandler: () => async () => new Response("ok"),
    };
    let rivalLog = null;
    const factory = createDurableAgentFactory({
      harness: () => ({
        async open({ store }) {
          await store.load();
          return {
            prompt(_input, { turnId }) {
              const result = (async () => {
                const { cursor: rec } = await store.append({ idempotencyKey: "k1", data: encoder.encode("1"), marks: [{ start: turnId }, { end: true }] });
                // Rival takes over before saveCheckpoint calls log.read().
                const cur = foldSessionLog(await rivalLog.read());
                await rivalLog.append({ k: "lease", a: rec, holder: "wkr_rival", epoch: cur.lastEpoch + 1, expiresAt: Date.now() + 60_000, pid: 2, host: "rival" });
                // saveCheckpoint sees fold.head !== head and returns without appending.
                await store.saveCheckpoint({ through: rec, data: encoder.encode("skipped-stale") });
                return { stopReason: "end_turn", usage: {} };
              })();
              return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() {} };
            },
            resume() { throw new Error("unexpected resume"); },
            get openTurn() { return null; },
            settled: async () => {},
            saveCheckpoint: async () => {},
            exportCheckpoint: async () => encoder.encode("[]"),
            close: async () => {},
          };
        },
      }),
      defaultDurability: async () => world(fakeWorld, { name: "oob-skip" }),
      name: "cpOobSkip",
    });
    const agent = factory({ durability: world(fakeWorld, { name: "oob-skip" }) });
    try {
      const internals = agent[Symbol.for("libfx.durableInternals")];
      const sessionId = "wrun_01J000000000000000000BSK1P";
      rivalLog = await internals.openLog(sessionId);
      await rivalLog.append({ k: "input", key: "prompt:p1", type: "prompt", messageId: "p1", agent: "default", input: "go" });
      await internals.deliver({ sessionId, type: "prompt", messageId: "p1" });
      for (let tries = 0; internals.liveWorkers() > 0; tries += 1) {
        assert.ok(tries < 200, "worker did not exit");
        await sleep(10);
      }
      assert.equal(createdKinds.includes("checkpoint"), false, `stale checkpoint must not be appended on OOB World (${JSON.stringify(createdKinds)})`);
    } finally {
      await agent.close();
    }
  });

  test("checkpoint-fence: saveCheckpoint skips non-canonical through values such as 0 and 003", async () => {
    const dur = memory();
    let recCursor = null;
    const factory = createDurableAgentFactory({
      harness: () => ({
        async open({ store }) {
          await store.load();
          return {
            prompt(_input, { turnId }) {
              const result = (async () => {
                recCursor = (await store.append({ idempotencyKey: "k1", data: encoder.encode("1"), marks: [{ start: turnId }, { end: true }] })).cursor;
                for (const bad of ["0", "00", `00${recCursor}`, "", "-1", ` ${recCursor} `, `${recCursor}.0`, null, Number(recCursor)]) {
                  await store.saveCheckpoint({ through: bad, data: encoder.encode(`bad-${String(bad)}`) });
                }
                await store.saveCheckpoint({ through: recCursor, data: encoder.encode("good") });
                return { stopReason: "end_turn", usage: {} };
              })();
              return { result, steer: async () => {}, cancel() {}, async *[Symbol.asyncIterator]() {} };
            },
            resume() { throw new Error("unexpected resume"); },
            get openTurn() { return null; },
            settled: async () => {},
            saveCheckpoint: async () => {},
            exportCheckpoint: async () => encoder.encode("[]"),
            close: async () => {},
          };
        },
      }),
      defaultDurability: async () => dur,
      name: "cpCanon",
    });
    const agent = factory({ durability: dur });
    try {
      const log = await agent[Symbol.for("libfx.durableInternals")].openLog("cp-canon");
      await agent.session("cp-canon").prompt("first", { messageId: "p1" }).result;
      const raw = await log.readSince("0");
      const cps = raw.filter(({ entry }) => entry.k === "checkpoint");
      assert.equal(cps.length, 1, "only canonical positive cursor checkpoint saved");
      assert.equal(cps[0].entry.through, recCursor);
      assert.equal(decoder.decode(Buffer.from(cps[0].entry.data, "base64")), "good");
    } finally {
      await agent.close();
    }
  });

  test("checkpoint-fence: malformed and future checkpoint anchors are ignored without shadowing valid checkpoints", () => {
    const base = [
      { cursor: "1", entry: { k: "lease", a: null, holder: "h1", epoch: 1 } },
      { cursor: "2", entry: { k: "record", a: "1", data: "", marks: [{ start: "p1" }, { end: true }] } },
      { cursor: "3", entry: { k: "checkpoint", a: "2", through: "2", data: "valid-early", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } } },
    ];
    for (const badA of ["", "0", 0, true, false, Infinity, -1, -0.5, "-1", "-0.5", "02", "04", " 4 ", NaN, "abc", "4", "99"]) {
      const log = [...base, { cursor: "4", entry: { k: "checkpoint", a: badA, through: "2", data: "malformed", pending: [], recent: [] } }];
      assert.equal(foldSessionLog(log).checkpoint?.data, "valid-early", `bad a=${JSON.stringify(badA)} must be ignored`);
    }
    // A future `a: "99"` sitting below a newer valid checkpoint cannot kill or shadow it.
    const withFutureBelow = [
      ...base,
      { cursor: "4", entry: { k: "checkpoint", a: "99", through: "2", data: "future-below", pending: [], recent: [] } },
      { cursor: "5", entry: { k: "input", key: "prompt:p2", type: "prompt", messageId: "p2" } },
      { cursor: "6", entry: { k: "checkpoint", a: "2", through: "2", data: "valid-newer", pending: [], recent: ["p1"] } },
    ];
    assert.equal(foldSessionLog(withFutureBelow).checkpoint?.data, "valid-newer");
    // Empty chain `a: null` and legacy `a === undefined` remain accepted.
    assert.equal(foldSessionLog([{ cursor: "3", entry: { k: "checkpoint", a: null, through: "0", data: "empty-ok" } }]).checkpoint?.data, "empty-ok");
    assert.equal(foldSessionLog([{ cursor: "3", entry: { k: "checkpoint", through: "2", data: "legacy-ok" } }]).checkpoint?.data, "legacy-ok");
  });

  test("checkpoint-fence: checkpoint with a < through is ignored so memory and world reads match", async () => {
    const entries = [
      { k: "lease", a: null, holder: "h1", epoch: 1 },
      { k: "record", a: "1", data: "", marks: [{ start: "p1" }, { end: true }] },
      { k: "checkpoint", a: "2", through: "2", data: "valid-2", pending: [], recent: ["p1"], lease: { holder: "h1", epoch: 1 } },
      { k: "input", key: "prompt:p2", type: "prompt", messageId: "p2" },
      { k: "input", key: "prompt:p3", type: "prompt", messageId: "p3" },
      { k: "input", key: "prompt:p4", type: "prompt", messageId: "p4" },
      { k: "input", key: "prompt:p5", type: "prompt", messageId: "p5" },
      { k: "input", key: "prompt:p6", type: "prompt", messageId: "p6" },
      { k: "input", key: "prompt:p7", type: "prompt", messageId: "p7" },
      { k: "checkpoint", a: "2", through: "8", data: "inverted", pending: [], recent: ["p1"] },
    ];
    const items = entries.map((entry, i) => ({ cursor: String(i + 1), entry }));
    assert.equal(foldSessionLog(items).checkpoint?.data, "valid-2");
    const ext = extendLogView({ entries: items.slice(2, 9), through: 2 }, [items[9]]);
    assert.ok(ext);
    assert.equal(ext.through, 2);
    // Compare memory().read() and world().read() with identical slot layout (1..10).
    const memBackend = await memory().create();
    const memLog = await memBackend.session("cp-inv");
    const runs = new Map();
    const runId = "wrun_01J0000000000000000CP1NVRT";
    const worldEvents = entries.map((entry, i) => ({
      eventType: "step_created",
      eventId: `evnt_${String(i + 1).padStart(26, "0")}`,
      runId,
      createdAt: new Date(),
      eventData: { stepName: "fx.log", input: encoder.encode(JSON.stringify(entry)) },
    }));
    runs.set(runId, worldEvents);
    for (const entry of entries) await memLog.append(entry);
    const fakeWorld = {
      specVersion: 2,
      events: {
        async create() { throw new Error("unexpected create"); },
        async list({ runId: id, pagination = {} }) {
          const list = runs.get(id);
          if (!list) throw Object.assign(new Error("not found"), { status: 404 });
          const desc = [...list].reverse();
          const start = pagination.cursor ? Number(pagination.cursor) : 0;
          const limit = pagination.limit ?? 100;
          const slice = desc.slice(start, start + limit);
          const next = start + slice.length;
          return { data: slice, hasMore: next < desc.length, cursor: next < desc.length ? String(next) : undefined };
        },
      },
      streams: { async write() {}, async get() { return new ReadableStream({ start(c) { c.close(); } }); } },
      queue: async () => ({ messageId: "m" }),
      createQueueHandler: () => async () => new Response("ok"),
    };
    const worldAgent = createAgent({ durability: world(fakeWorld, { name: "inv" }) });
    try {
      const worldLog = await worldAgent[Symbol.for("libfx.durableInternals")].openLog(runId);
      const memRead = await memLog.read();
      const worldRead = await worldLog.read();
      assert.deepEqual(worldRead, memRead, "world.read() matches memory().read() when a checkpoint has a < through");
      assert.equal(memRead[0].cursor, "3", "both start right after the earlier valid checkpoint through=2");
      assert.equal(foldSessionLog(worldRead).checkpoint?.data, "valid-2");
    } finally {
      await worldAgent.close();
    }
  });

  test("checkpoint-fence: selection and extendLogView match the full-chain oracle across 20 seeds", () => {
    const isChained = (k) => k === "lease" || k === "release" || k === "record";
    const oracleLatest = (full) => {
      let head = null;
      let latest = null;
      for (const item of full) {
        if (!item.entry) continue;
        if (isChained(item.entry.k)) {
          if ((item.entry.a ?? null) === head) head = item.cursor;
        } else if (item.entry.k === "checkpoint") {
          if (item.entry.a === undefined || item.entry.a === head) latest = item;
        }
      }
      return latest;
    };
    for (let seed = 1; seed <= 20; seed += 1) {
      let s = seed * 2654435761;
      const rand = () => {
        s = (s * 1664525 + 1013904223) >>> 0;
        return s / 4294967296;
      };
      const full = [];
      const pastHeads = [null];
      let head = null;
      let through = 0;
      const count = 40;
      for (let slot = 1; slot <= count; slot += 1) {
        const cursor = String(slot);
        if (slot <= 2 || rand() < 0.1) {
          full.push({ cursor, entry: null });
          continue;
        }
        const r = rand();
        if (r < 0.18 && pastHeads.length > 0) {
          if (rand() < 0.25) {
            // Legacy or seed checkpoint (no `a`).
            const nextThrough = head === null ? null : String(Math.max(through, Number(head)));
            through = nextThrough === null ? 0 : Number(nextThrough);
            full.push({ cursor, entry: { k: "checkpoint", through: nextThrough, data: `c${slot}` } });
          } else {
            // Valid or stale fenced checkpoint referencing a previously valid chain head.
            const a = rand() < 0.5 ? head : pastHeads[Math.floor(rand() * pastHeads.length)];
            const aNum = a === null ? 0 : Number(a);
            const floorThrough = a === head ? through : 0;
            const span = Math.max(0, aNum - floorThrough);
            const cpThrough = String(floorThrough + Math.floor(rand() * (span + 1)));
            if (a === head) through = Math.max(through, Number(cpThrough));
            full.push({ cursor, entry: { k: "checkpoint", a, through: cpThrough, data: `c${slot}` } });
          }
        } else if (r < 0.4) {
          full.push({ cursor, entry: { k: "input", key: `prompt:p${slot}`, type: "prompt", messageId: `p${slot}` } });
        } else {
          const kind = ["lease", "record", "release"][Math.floor(rand() * 3)];
          const a = rand() < 0.7 ? head : pastHeads[Math.floor(rand() * pastHeads.length)];
          full.push({ cursor, entry: { k: kind, a } });
          if (a === head) {
            head = cursor;
            pastHeads.push(cursor);
          }
        }
      }
      const log = full.filter((item) => item.entry !== null);
      const expected = oracleLatest(full);
      const expectedThrough = expected ? (expected.entry.through === null ? 0 : Number(expected.entry.through)) : 0;
      const got = foldSessionLog(log).checkpoint;
      assert.equal(got?.data ?? null, expected?.entry.data ?? null, `seed ${seed} full fold`);
      const suffix = log.filter(({ cursor }) => Number(cursor) > expectedThrough);
      assert.equal(foldSessionLog(suffix).checkpoint?.data ?? null, expected?.entry.data ?? null, `seed ${seed} suffix fold`);
      for (let cut = 0; cut <= log.length; cut += 1) {
        const prefix = log.slice(0, cut);
        const prefixFull = full.slice(0, cut === 0 ? 0 : Number(log[cut - 1].cursor));
        const pCp = oracleLatest(prefixFull);
        const pThrough = pCp ? (pCp.entry.through === null ? 0 : Number(pCp.entry.through)) : 0;
        const view = { entries: prefix.filter(({ cursor }) => Number(cursor) > pThrough), through: pThrough };
        const next = extendLogView(view, log.slice(cut));
        if (next === null) continue;
        assert.equal(next.through, expectedThrough, `seed ${seed} cut ${cut} through`);
        assert.equal(foldSessionLog(next.entries).checkpoint?.data ?? null, expected?.entry.data ?? null, `seed ${seed} cut ${cut} cp`);
      }
    }
  });
}

test("post-write fence falls back on hasMore, lazy payloads, and slot gaps", async () => {
  const ev = (n) => `evnt_${String(n).padStart(26, "0")}`;
  const logEv = (n, entry) => ({ eventId: ev(n), eventType: "step_created", eventData: { stepName: "fx.log", input: encoder.encode(JSON.stringify(entry)) } });
  const rival = (a = "3") => ({ k: "lease", a, holder: "wkr_rival", epoch: 1, expiresAt: Date.now() + 60_000 });
  const note = (n) => ({ k: "note", n });
  const ours = (a = "3") => ({ k: "lease", a, holder: "wkr_ours", epoch: 1, expiresAt: Date.now() + 60_000 });
  let caseId = 0;
  const runCase = async ({ a = "3", createResult, listEvents }) => {
    let listCalls = 0;
    let lastParams = null;
    const fakeWorld = {
      events: {
        async create(_runId, event) {
          if (event.eventType === "run_created") return { event: { eventId: ev(1) } };
          if (event.eventType === "run_started") return { event: { eventId: ev(2) } };
          return createResult;
        },
        async list(params) {
          listCalls += 1;
          lastParams = params;
          return { data: listEvents, hasMore: false, cursor: null };
        },
      },
      streams: {},
      createQueueHandler: (_prefix, fn) => fn,
      registerHandler: () => {},
    };
    const agent = createAgent({ durability: world(() => fakeWorld, { name: "fence", store: `fence-case-${++caseId}` }) });
    try {
      const log = await agent[Symbol.for("libfx.durableInternals")].openLog("wrun_0123456789");
      try {
        return { value: await log.append(ours(a)), error: null, listCalls, lastParams };
      } catch (error) {
        return { value: null, error, listCalls, lastParams };
      }
    } finally {
      await agent.close();
    }
  };

  // Truncated page (hasMore: true) hides a rival.
  const truncated = await runCase({
    createResult: { event: { eventId: ev(5) }, events: [], hasMore: true },
    listEvents: [logEv(5, ours()), logEv(4, rival())],
  });
  assert.equal(truncated.error?.code, "FX_FENCED", "hasMore with empty events must fall back and fence");
  assert.equal(truncated.listCalls, 1);
  assert.equal(truncated.lastParams?.resolveData, "all");

  // hasMore: true still falls back even when a slot count matches.
  const truncatedFull = await runCase({
    createResult: { event: { eventId: ev(5) }, events: [logEv(4, note(1))], hasMore: true },
    listEvents: [logEv(5, ours()), logEv(4, rival())],
  });
  assert.equal(truncatedFull.error?.code, "FX_FENCED", "hasMore must not trust reported events");
  assert.equal(truncatedFull.listCalls, 1);

  // Lazy/unresolved fx.log payload hides a rival.
  const lazy = await runCase({
    createResult: {
      event: { eventId: ev(5) },
      events: [{ eventId: ev(4), eventType: "step_created", eventData: { stepName: "fx.log", input: { $ref: "blob_4" } } }],
      hasMore: false,
    },
    listEvents: [logEv(5, ours()), logEv(4, rival())],
  });
  assert.equal(lazy.error?.code, "FX_FENCED", "lazy payload must fall back and fence");
  assert.equal(lazy.listCalls, 1);
  assert.equal(lazy.lastParams?.resolveData, "all");

  // Slot gap (missing slot 4 between after=3 and slot=6).
  const gap = await runCase({
    createResult: { event: { eventId: ev(6) }, events: [logEv(5, note(1))], hasMore: false },
    listEvents: [logEv(6, ours()), logEv(5, note(1)), logEv(4, rival())],
  });
  assert.equal(gap.error?.code, "FX_FENCED", "missing slot must fall back and fence");
  assert.equal(gap.listCalls, 1);

  // Duplicate slot cannot mask a missing slot.
  const dup = await runCase({
    createResult: { event: { eventId: ev(6) }, events: [logEv(5, note(1)), logEv(5, note(1))], hasMore: false },
    listEvents: [logEv(6, ours()), logEv(5, note(1)), logEv(4, rival())],
  });
  assert.equal(dup.error?.code, "FX_FENCED", "duplicate slot must not mask a gap");
  assert.equal(dup.listCalls, 1);

  // Out-of-range slots (after and slot itself) cannot mask a missing slot.
  const edges = await runCase({
    createResult: { event: { eventId: ev(5) }, events: [logEv(3, note(0)), logEv(5, ours())], hasMore: false },
    listEvents: [logEv(5, ours()), logEv(4, rival())],
  });
  assert.equal(edges.error?.code, "FX_FENCED", "boundary slots must not mask a gap");
  assert.equal(edges.listCalls, 1);

  // Complete, resolved events avoid an extra events.list call.
  const complete = await runCase({
    createResult: { event: { eventId: ev(6) }, events: [{ eventId: ev(4), eventType: "run_started" }, logEv(5, note(1))] },
    listEvents: [],
  });
  assert.equal(complete.error, null);
  assert.equal(complete.value, "6");
  assert.equal(complete.listCalls, 0, "complete resolved events must not trigger events.list");

  // Rival already present alongside hasMore: true throws without listing.
  const rivalFirst = await runCase({
    createResult: { event: { eventId: ev(5) }, events: [logEv(4, rival())], hasMore: true },
    listEvents: [],
  });
  assert.equal(rivalFirst.error?.code, "FX_FENCED");
  assert.equal(rivalFirst.listCalls, 0, "visible rival with hasMore must fence immediately");
});

test("a closed owned World rejects a late delivery when its queue is durable", async () => {
  for (const queueDurable of [true, false]) {
    let registered = null;
    const fakeWorld = {
      events: { create: async () => ({}), list: async () => ({ data: [], hasMore: false }) },
      streams: {},
      createQueueHandler: (_prefix, fn) => fn,
      registerHandler: (_prefix, fn) => { registered = fn; },
    };
    const agent = createAgent({ durability: world(() => fakeWorld, { name: "owned-close", store: `owned-close-${queueDurable}`, queueDurable }) });
    const sid = await agent.newSessionId();
    await agent.close();
    const payload = { runId: sid, input: { type: "prompt", messageId: "m-late", sessionId: sid, agent: "default" } };
    const meta = { queueName: "__libfx_wkf_workflow_session", messageId: "q-late", attempt: 1 };
    if (queueDurable) {
      await assert.rejects(() => registered(payload, meta), /no libfx agent is listening/);
    } else {
      assert.equal(await registered(payload, meta), undefined);
    }
  }
});

test("agent.close() unlistens before draining active work and refuses late deliveries", async () => {
  for (const { queueDurable, owned, rejects } of [
    { queueDurable: true, owned: true, rejects: true },
    { queueDurable: false, owned: true, rejects: false },
    { queueDurable: false, owned: false, rejects: true },
  ]) {
    const base = memory();
    let unlistened = 0;
    let lateSessionOpens = 0;
    let savedListener = null;
    const durability = {
      ...base,
      create: () => {
        const backend = base.create();
        const origListen = backend.listen.bind(backend);
        const origSession = backend.session.bind(backend);
        return {
          ...backend,
          queueDurable,
          durability: { owned },
          session(id) {
            if (id === "other-session") lateSessionOpens += 1;
            return origSession(id);
          },
          listen(fn, name) {
            savedListener = fn;
            const stop = origListen(fn, name);
            return () => {
              unlistened += 1;
              stop();
            };
          },
        };
      },
    };
    const agent = createAgent({ durability });
    const held = holdStep("closewait-1");
    const turn = textOf(agent.session().prompt("closewait", { messageId: "m-active" }));
    await held.holding;
    const closing = agent.close();
    assert.equal(unlistened, 1, `unlisten must run before draining active work (queueDurable=${queueDurable}, owned=${owned})`);
    const beforePrompted = prompted.length;
    const late = { type: "prompt", messageId: "m-late", sessionId: "other-session", agent: "default" };
    if (rejects) {
      await assert.rejects(() => savedListener(late, { messageId: "q-late", attempt: 1 }), /agent is closed/);
    } else {
      assert.equal(await savedListener(late, { messageId: "q-late", attempt: 1 }), undefined);
    }
    assert.equal(lateSessionOpens, 0, "late delivery must not open a worker session on a closing agent");
    assert.equal(prompted.length, beforePrompted, "late delivery must not run against a closing agent");
    held.release();
    await closing;
    assert.equal((await turn).result.stopReason, "end_turn");
  }

  // Closing while backend.start() is pending skips listen() and still closes.
  const base = memory();
  let releaseStart;
  let startEntered;
  const started = new Promise((resolve) => { startEntered = resolve; });
  let listenCalls = 0;
  let closeCalls = 0;
  const pendingDurability = {
    ...base,
    create: () => {
      const backend = base.create();
      return {
        ...backend,
        async start() {
          startEntered();
          await new Promise((resolve) => { releaseStart = resolve; });
        },
        listen(...args) {
          listenCalls += 1;
          return backend.listen(...args);
        },
        async close() {
          closeCalls += 1;
        },
      };
    },
  };
  const agent = createAgent({ durability: pendingDurability });
  const init = agent.newSessionId().catch(() => {});
  await started;
  const closing = agent.close();
  releaseStart();
  await closing;
  await init;
  assert.equal(listenCalls, 0, "listen must not attach after close() began");
  assert.equal(closeCalls, 1, "backend must still close once start() resolves");
});

if (durabilityKind === "queue") {
  test("fresh image prompt preserves log.fresh(), skips getInfo, uploads concurrently, and deduplicates identical images", async () => {
    const dir = await mkdtemp(join(tmpdir(), "libfx-img-par-"));
    dirs.push(dir);
    const { durability: base } = await queueWorldAt(dir, { queueLeases: true, runInRequest: true, maxDurationMs: 60_000 });
    const imgA = { type: "image", mimeType: "image/png", data: Buffer.from("img-a").toString("base64") };
    const imgB = { type: "image", mimeType: "image/png", data: Buffer.from("img-b").toString("base64") };
    let listsBeforeInput = 0;
    let infoCalls = 0;
    let writes = 0;
    let inFlight = 0;
    let maxInFlight = 0;
    let sawInput = false;
    let releaseWrites;
    const writeGate = new Promise((resolve) => { releaseWrites = resolve; });
    const durability = {
      ...base,
      world: async () => {
        const w = await base.world();
        const list = w.events.list.bind(w.events);
        const create = w.events.create.bind(w.events);
        const getInfo = w.streams.getInfo.bind(w.streams);
        const write = w.streams.write.bind(w.streams);
        return Object.assign(Object.create(w), {
          events: Object.assign(Object.create(w.events), {
            list(...args) {
              if (!sawInput) listsBeforeInput += 1;
              return list(...args);
            },
            create(runId, data, params) {
              if (data?.eventType === "step_created") sawInput = true;
              return create(runId, data, params);
            },
          }),
          streams: Object.assign(Object.create(w.streams), {
            getInfo(...args) {
              infoCalls += 1;
              return getInfo(...args);
            },
            async write(runId, name, chunk) {
              if (!sawInput) {
                writes += 1;
                inFlight += 1;
                if (inFlight > maxInFlight) maxInFlight = inFlight;
                if (writes === 2) releaseWrites();
                await writeGate;
                inFlight -= 1;
              }
              return write(runId, name, chunk);
            },
          }),
        });
      },
    };
    const agent = createAgent({ durability });
    const turn = agent.session().prompt([imgA, imgB, imgA], { messageId: "img1" });
    await turn.accepted;
    assert.equal(listsBeforeInput, 0, "fresh image prompt skips log.read() before input");
    assert.equal(infoCalls, 0, "fresh image prompt skips getInfo probes");
    assert.equal(writes, 2, "duplicate imgA is written only once");
    assert.equal(maxInFlight, 2, "distinct images upload concurrently");
    await turn.result;
    await agent.close();
  });
}

// LIBFX_TEST_ONLY runs only the tests whose names contain it.
const only = process.env.LIBFX_TEST_ONLY;
const selected = only ? tests.filter(([name]) => name.includes(only)) : tests;
let failed = 0;
for (const [name, fn] of selected) {
  const started = performance.now();
  try {
    let timer;
    await Promise.race([fn(), new Promise((_resolve, reject) => { timer = setTimeout(() => reject(new Error("timed out after 30s")), 30_000); })]).finally(() => clearTimeout(timer));
    console.log(`ok ${name} (${(performance.now() - started).toFixed(0)}ms)`);
  } catch (error) {
    failed += 1;
    console.log(`FAIL ${name}\n  ${error?.stack ?? error}`);
  }
}
await closeAppWorlds?.();
await closeQueueWorlds?.();
for (const dir of dirs) await rm(dir, { recursive: true, force: true }).catch(() => {});
console.log(`${selected.length - failed}/${selected.length} core tests passed (${durabilityKind})`);
process.exit(failed ? 1 : 0);
