// The lock drivers' trace order (lock-trace.ts), on any platform: the Keychain
// and refresh cases that use it run only where their fx runs, but the order
// they hand TLC is pure.
import { expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { tlcToolchain } from "../lib/tlc";
import { lastRecordAt, pastRecords, searchBudget, tieRank, traceOrder } from "./lock-trace";
import { checkTrace, type TraceRecord } from "./trace";

const rec = (event: string, p: string, at: number): TraceRecord => ({ event, data: { p, at }, at });
const order = (records: TraceRecord[]) => traceOrder(records).map((r) => `${r.event}:${(r.data as { p: string }).p}`);

test("time comes first, whatever the kinds", () => {
  expect(order([rec("take", "w", 4), rec("release", "h", 5), rec("thaw", "h", 6)])).toEqual(["take:w", "release:h", "thaw:h"]);
});

test("a thaw comes before the release it lets the thawed holder make, at the same millisecond", () => {
  // The release is given first, as the drivers fold process records in after the harness's.
  expect(order([rec("release", "holder", 12045), rec("thaw", "holder", 12045)])).toEqual(["thaw:holder", "release:holder"]);
});

test("a release, a kill, and a foreign holder's release come before another process's take at the same millisecond", () => {
  for (const free of ["release", "kill", "foreign_release"]) {
    expect(order([rec("take", "waiter", 7), rec(free, "holder", 7)])).toEqual([`${free}:holder`, "take:waiter"]);
  }
});

test("a thaw comes before a waiter's give-up at the same millisecond, which pastRecords never lets happen", () => {
  expect(order([rec("giveup", "waiter", 9), rec("thaw", "holder", 9)])).toEqual(["thaw:holder", "giveup:waiter"]);
});

test("one process's own lines keep the order it wrote them, against their kinds", () => {
  // A take then a release in one millisecond: the rank alone would put the release first.
  expect(order([rec("take", "p", 3), rec("release", "p", 3), rec("take", "q", 3)])).toEqual(["take:p", "release:p", "take:q"]);
});

test("the harness's steps keep the order it took them, whatever process they name", () => {
  expect(order([rec("freeze", "a", 2), rec("thaw", "b", 2)])).toEqual(["freeze:a", "thaw:b"]);
  // A step on a process is the harness's, not that process's line: against another process's line it goes by its kind.
  expect(order([rec("stamp", "b", 2), rec("freeze", "a", 2)])).toEqual(["freeze:a", "stamp:b"]);
});

test("a process's own lines go before the freeze or the kill that stops it in the same millisecond", () => {
  // The harness notes a freeze after the stop, and a process writes nothing once stopped or dead.
  expect(order([rec("take", "a", 2), rec("freeze", "a", 2)])).toEqual(["take:a", "freeze:a"]);
  // The take came before the kill; a kill first would leave the dead process holding the lock at 7.
  expect(order([rec("kill", "P", 6), rec("take", "P", 6), rec("take", "Q", 7)])).toEqual(["take:P", "kill:P", "take:Q"]);
});

test("a hold that ends in its millisecond goes before one that goes on past it, though the other is given first (the review's v1b)", () => {
  expect(order([rec("take", "waiter", 100), rec("take", "holder", 100), rec("stamp", "holder", 100), rec("release", "holder", 100), rec("release", "waiter", 150)]))
    .toEqual(["take:holder", "stamp:holder", "release:holder", "take:waiter", "release:waiter"]);
});

test("a take waits for the hold it would break, even behind a stamp the rank puts after it", () => {
  expect(order([rec("take", "P", 5), rec("take", "Q", 5), rec("release", "Q", 5), rec("stamp", "P", 5), rec("release", "P", 5)]))
    .toEqual(["take:P", "stamp:P", "release:P", "take:Q", "release:Q"]);
});

test("waiters folded in before the holder keep the holder's take before its release (the gate's inputs)", () => {
  expect(order([rec("giveup", "Q", 5), rec("giveup", "Q", 5), rec("take", "P", 5), rec("release", "P", 5)]))
    .toEqual(["giveup:Q", "giveup:Q", "take:P", "release:P"]);
  expect(order([rec("giveup", "Q", 5), rec("giveup", "R", 5), rec("take", "P", 5), rec("release", "P", 5)]))
    .toEqual(["giveup:Q", "giveup:R", "take:P", "release:P"]);
});

test("a thaw after a kill does not bring the killed process back: its take stays before the kill", () => {
  const input = [rec("take", "P", 1), rec("kill", "P", 1), rec("thaw", "P", 1), rec("take", "Q", 2), rec("release", "Q", 3)];
  expect(order(input)).toEqual(["take:P", "kill:P", "thaw:P", "take:Q", "release:Q"]);
});

const haveTlc = (() => {
  try {
    tlcToolchain();
    return true;
  } catch {
    return false;
  }
})();

test.skipIf(!haveTlc)("TLC accepts the kill then thaw trace in the order traceOrder gives, as the store lock driver checks it", async () => {
  const input = [rec("take", "P", 1), rec("kill", "P", 1), rec("thaw", "P", 1), rec("take", "Q", 2), rec("release", "Q", 3)];
  const dir = mkdtempSync(join(tmpdir(), "lock-trace-"));
  try {
    // The constants store-lock-budget.test.ts gives StoreLockBudgetTrace.tla.
    const verdict = await checkTrace({ module: "StoreLockBudget", records: traceOrder(input), dir, constants: { ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 } });
    expect(verdict.broken ?? []).toEqual([]);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

/** `traceOrder(input)`, its time in milliseconds, and the lines it warned. */
function timed(input: TraceRecord[]) {
  const warned: string[] = [];
  const t0 = performance.now();
  const out = traceOrder(input, (line) => warned.push(line));
  return { out: out.map((r) => `${r.event}:${(r.data as { p: string }).p}`), ms: performance.now() - t0, warned };
}

for (const n of [30, 100]) {
  test(`a millisecond no order fits, with ${n} give-ups from ${n} writers and one stray stamp, ends at once in the rank order`, () => {
    const input = [...Array.from({ length: n }, (_, k) => rec("giveup", `w${k}`, 4)), rec("stamp", "Z", 4)];
    const { out, ms, warned } = timed(input);
    console.log(`${n} give-ups and a stray stamp: ${ms.toFixed(1)} ms`);
    expect(ms).toBeLessThan(250);
    expect(out).toEqual(input.map((r) => `${r.event}:${(r.data as { p: string }).p}`));
    // Give-ups never need the search, so it is exact here and says nothing.
    expect(warned).toEqual([]);
  });

  test(`a millisecond no order fits, with ${n} writers that take and release and one stray stamp, stops at the search budget and says so`, () => {
    const input = [...Array.from({ length: n }, (_, k) => [rec("take", `w${k}`, 4), rec("release", `w${k}`, 4)]).flat(), rec("stamp", "Z", 4)];
    const { out, ms, warned } = timed(input);
    console.log(`${n} holders and a stray stamp: ${ms.toFixed(1)} ms; ${warned.join(" | ")}`);
    expect(ms).toBeLessThan(1_000);
    expect(out).toEqual(input.map((r) => `${r.event}:${(r.data as { p: string }).p}`));
    expect(warned).toHaveLength(1);
    expect(warned[0]).toContain("millisecond 4");
    expect(warned[0]).toContain(`${searchBudget} search steps`);
  });

  test(`a crowded millisecond that fits only one way, ${n} writers, still finds it`, () => {
    // w0's hold lasts past the millisecond and is given first; every other writer takes and releases.
    const input = [rec("take", "w0", 4), rec("release", "w0", 9), ...Array.from({ length: n - 1 }, (_, k) => [rec("take", `w${k + 1}`, 4), rec("release", `w${k + 1}`, 4)]).flat()];
    const { out, ms, warned } = timed(input);
    console.log(`${n} writers, one fitting order: ${ms.toFixed(1)} ms`);
    expect(ms).toBeLessThan(1_000);
    expect(out).toEqual([...Array.from({ length: n - 1 }, (_, k) => [`take:w${k + 1}`, `release:w${k + 1}`]).flat(), "take:w0", "release:w0"]);
    expect(warned).toEqual([]);
  });
}

// Two alphabets from two processes and the harness: every kind the drivers
// write, and the kinds that open, close, or need a hold of the lock, with a
// thaw that may come after a kill.
const kinds: [string, string][] = [
  ["take", "P"], ["release", "P"], ["giveup", "P"],
  ["take", "Q"], ["release", "Q"], ["giveup", "Q"],
  ["thaw", "P"], ["kill", "Q"], ["freeze", "P"],
];
const holds: [string, string][] = [
  ["take", "P"], ["release", "P"], ["stamp", "P"],
  ["take", "Q"], ["release", "Q"], ["thaw", "P"],
  ["kill", "P"], ["foreign", "O"], ["foreign_release", "O"],
];
const harnessKinds = new Set(["freeze", "thaw", "kill", "foreign", "foreign_release", "scribble"]);
const writer = (r: TraceRecord) => (harnessKinds.has(r.event) ? "harness" : (r.data as { p: string }).p);
const holder = (r: TraceRecord) => (r.data as { p: string }).p;
const rankOf = (r: TraceRecord) => tieRank[r.event] ?? 6;

interface World {
  owner: string | null;
  frozen: ReadonlySet<string>;
  killed: ReadonlySet<string>;
}

const start: World = { owner: null, frozen: new Set(), killed: new Set() };
const worldText = (w: World) => `${w.owner}|${[...w.frozen].sort()}|${[...w.killed].sort()}`;

/**
 * The world after `r`, or null when `r` could not have come now, whatever
 * the clock: one owner of the lock at a time (`OneOwner` in
 * StoreLockBudgetTrace.tla and RefreshLeaseTrace.tla: no take or foreign
 * hold while another holds it, no stamp but the holder's), and no line from
 * a process while it is frozen or after its kill, which no thaw undoes.
 * With `always`, never null.
 */
function next(w: World, r: TraceRecord, always: boolean): World | null {
  const p = holder(r);
  let ok = writer(r) === "harness" || !(w.frozen.has(p) || w.killed.has(p));
  let owner = w.owner;
  if (r.event === "take" || r.event === "foreign") {
    ok &&= owner === null;
    owner = p;
  } else if (r.event === "stamp") {
    ok &&= owner === p;
  } else if ((r.event === "release" || r.event === "kill" || r.event === "foreign_release") && owner === p) {
    owner = null;
  }
  if (!ok && !always) return null;
  let { frozen, killed } = w;
  if (r.event === "freeze") frozen = new Set(frozen).add(p);
  if (r.event === "thaw" && frozen.has(p)) {
    const copy = new Set(frozen);
    copy.delete(p);
    frozen = copy;
  }
  if (r.event === "kill") killed = new Set(killed).add(p);
  return { owner, frozen, killed };
}

/**
 * The order of `input` the rules ask for, found by listing orders, not as
 * lock-trace.ts searches. Millisecond by millisecond, from the world the
 * earlier ones left: of the orders that keep each writer's given order, the
 * first by rank and then by place in the input at each step, among those in
 * which every record could have come, or among all of them when none could.
 * Also whether every millisecond had an order that could have come, and
 * whether every such order of a millisecond left the same world: then no
 * choice in one millisecond can change what the next one allows.
 */
function expected(input: readonly TraceRecord[]): { order: TraceRecord[]; possible: boolean; oneEnd: boolean } {
  const key = new Map(input.map((r, k) => [r, rankOf(r) * 1_000 + k]));
  const order: TraceRecord[] = [];
  let world = start;
  let possible = true;
  let oneEnd = true;
  for (const at of [...new Set(input.map((r) => r.at ?? 0))].sort((a, b) => a - b)) {
    const queues = new Map<string, TraceRecord[]>();
    for (const r of input) if ((r.at ?? 0) === at) queues.set(writer(r), [...(queues.get(writer(r)) ?? []), r]);
    const lists = [...queues.values()];
    const size = lists.reduce((n, q) => n + q.length, 0);
    const taken = lists.map(() => 0);
    const got: TraceRecord[] = [];
    // Each step's records in rank-then-place order, so the first whole order reached is the first of them.
    const choices = () => lists.flatMap((q, k) => (taken[k]! < q.length ? [k] : [])).sort((a, b) => key.get(lists[a]![taken[a]!]!)! - key.get(lists[b]![taken[b]!]!)!);
    let first: { got: TraceRecord[]; world: World } | null = null;
    const ends = new Set<string>();
    // Every order in which each record could come; `first` is the first of them.
    const walkAll = (w: World) => {
      if (got.length === size) {
        first ??= { got: [...got], world: w };
        ends.add(worldText(w));
        return;
      }
      for (const k of choices()) {
        const r = lists[k]![taken[k]!]!;
        const after = next(w, r, false);
        if (after === null) continue;
        got.push(r);
        taken[k]! += 1;
        walkAll(after);
        taken[k]! -= 1;
        got.pop();
      }
    };
    walkAll(world);
    if (ends.size > 1) oneEnd = false;
    if (first === null) {
      possible = false;
      // No order could: the first of all orders, the rank order, from the same world.
      while (got.length < size) {
        const k = choices()[0]!;
        const r = lists[k]![taken[k]!]!;
        got.push(r);
        taken[k]! += 1;
        world = next(world, r, true)!;
      }
      order.push(...got);
      continue;
    }
    const found: { got: TraceRecord[]; world: World } = first;
    order.push(...found.got);
    world = found.world;
  }
  return { order, possible, oneEnd };
}

/**
 * Why `out`, the order of `input`, breaks a rule, or null: (a) it is not a
 * permutation of the input; (b) in one millisecond a writer's records left
 * their given order; (c) it is not the order `expected` gives: millisecond
 * by millisecond, the first by rank and then by place, of the orders in
 * which every record could have come, or, when none could, of all orders
 * that keep (b); (d) a second call gives another order; (e) the output
 * could not have happened, though another order could have; (f) two orders
 * of one millisecond that could have happened leave it in different states,
 * which would let a choice there change what the next one allows. A process
 * writes its lines in time order, so its given order holds within each
 * millisecond, and time decides across them.
 */
function broken(input: TraceRecord[]): string | null {
  const out = traceOrder(input);
  if (out.length !== input.length || new Set(out).size !== input.length || !out.every((r) => input.includes(r))) return "(a) not a permutation";
  const again = traceOrder(input);
  if (again.some((r, k) => r !== out[k])) return "(d) not the same order twice";
  for (const w of new Set(input.map(writer))) {
    for (const at of new Set(input.map((r) => r.at ?? 0))) {
      const given = input.filter((r) => writer(r) === w && (r.at ?? 0) === at);
      const got = out.filter((r) => writer(r) === w && (r.at ?? 0) === at);
      if (given.some((r, k) => r !== got[k])) return `(b) ${w}'s order changed at ${at}`;
    }
  }
  const want = expected(input);
  if (!want.oneEnd) return "(f) two orders that could have happened leave a millisecond in different states";
  if (want.possible) {
    let world: World | null = start;
    for (const r of out) world = world && next(world, r, false);
    if (world === null) return "(e) the output could not have happened, though another order could have";
  }
  const k = out.findIndex((r, j) => r !== want.order[j]);
  if (k >= 0) return `(c) ${out[k]!.event}:${writer(out[k]!)} went before ${want.order[k]!.event}:${writer(want.order[k]!)}`;
  return null;
}

/** Every sequence of `n` of `symbols`, each record at the millisecond `at(k)` gives its place. */
function brokenCount(symbols: [string, string][], n: number, at: (k: number) => number): { runs: number; broken: number; first: string | null } {
  let runs = 0;
  let count = 0;
  let first: string | null = null;
  const picks = new Array<number>(n).fill(0);
  for (;;) {
    const input = picks.map((s, k) => rec(symbols[s]![0], symbols[s]![1], at(k)));
    runs += 1;
    const why = broken(input);
    if (why) {
      count += 1;
      first ??= `${why} in [${input.map((r) => `${r.event}:${holder(r)}@${r.at}`).join(" ")}]`;
    }
    let k = n - 1;
    while (k >= 0 && picks[k] === symbols.length - 1) picks[k--] = 0;
    if (k < 0) return { runs, broken: count, first };
    picks[k]! += 1;
  }
}

// Late and early records interleave: places 0 and 2 at 9 ms, the rest at 8.
const twoMs = (k: number) => (k === 0 || k === 2 ? 9 : 8);

for (const [name, symbols] of [["every kind", kinds], ["the hold kinds", holds]] as const) {
  for (const [span, at] of [["one millisecond", () => 7], ["two milliseconds", twoMs]] as const) {
    test(`every sequence of 4 and 5 records of ${name} over ${span} keeps the six rules`, () => {
      const four = brokenCount(symbols, 4, at);
      const five = brokenCount(symbols, 5, at);
      console.log(`${name}, ${span}: 4 records ${four.broken}/${four.runs} broken, 5 records ${five.broken}/${five.runs} broken${four.first ?? five.first ? `; first: ${four.first ?? five.first}` : ""}`);
      expect(four.runs).toBe(6_561);
      expect(five.runs).toBe(59_049);
      expect(four.broken + five.broken).toBe(0);
    }, 30_000);
  }
}

test("a kind with no rank goes after every ranked one, and the input is left as it was", () => {
  const input = [rec("mystery", "a", 1), rec("stamp", "b", 1)];
  expect(order(input)).toEqual(["stamp:b", "mystery:a"]);
  expect(input.map((r) => r.event)).toEqual(["mystery", "stamp"]);
});

test("the latest record is none for no records, and the latest of every process's for several", () => {
  expect(lastRecordAt([])).toBeNull();
  expect(lastRecordAt([5])).toBe(5);
  // Two processes' records, of any kind, in any order.
  expect(lastRecordAt([...[3, 9], ...[12, 1]])).toBe(12);
});

test("pastRecords returns at once for no records, without reading the clock", async () => {
  let reads = 0;
  await pastRecords([], () => { reads += 1; return 0; });
  expect(reads).toBe(0);
});

test("pastRecords waits until the clock is past the latest record of every process", async () => {
  const clock = [8, 11, 12, 13];
  const seen: number[] = [];
  await pastRecords([...[3, 12], ...[7]], () => { const t = clock[seen.length] ?? 99; seen.push(t); return t; });
  // 12 is not past 12; 13 is.
  expect(seen).toEqual([8, 11, 12, 13]);
});

test("pastRecords reads the clock once when it is already past", async () => {
  let reads = 0;
  await pastRecords([4], () => { reads += 1; return 5; });
  expect(reads).toBe(1);
});
