// The lock drivers' trace order (lock-trace.ts), on any platform: the Keychain
// and refresh cases that use it run only where their fx runs, but the order
// they hand TLC is pure.
import { expect, test } from "bun:test";
import { lastRecordAt, pastRecords, tieRank, traceOrder } from "./lock-trace";
import type { TraceRecord } from "./trace";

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
  // A step on a process is the harness's, not that process's line: it goes by its kind.
  expect(order([rec("stamp", "a", 2), rec("freeze", "a", 2)])).toEqual(["freeze:a", "stamp:a"]);
});

test("waiters folded in before the holder keep the holder's take before its release (the gate's inputs)", () => {
  expect(order([rec("giveup", "Q", 5), rec("giveup", "Q", 5), rec("take", "P", 5), rec("release", "P", 5)]))
    .toEqual(["giveup:Q", "giveup:Q", "take:P", "release:P"]);
  expect(order([rec("giveup", "Q", 5), rec("giveup", "R", 5), rec("take", "P", 5), rec("release", "P", 5)]))
    .toEqual(["giveup:Q", "giveup:R", "take:P", "release:P"]);
});

// Every record kind the drivers write, from two processes and the harness.
const symbols: [string, string][] = [
  ["take", "P"], ["release", "P"], ["giveup", "P"],
  ["take", "Q"], ["release", "Q"], ["giveup", "Q"],
  ["thaw", "P"], ["kill", "Q"], ["freeze", "P"],
];
const harnessKinds = new Set(["freeze", "thaw", "kill", "foreign", "foreign_release", "scribble"]);
const writer = (r: TraceRecord) => (harnessKinds.has(r.event) ? "harness" : (r.data as { p: string }).p);

/**
 * Why `out`, the order of `input`, breaks a rule, or null: (a) it is not a
 * permutation of the input; (b) in one millisecond a writer's records left
 * their given order; (c) in one millisecond a record went before the head of
 * another writer's records with a lower rank, or time went back; (d) a second
 * call gives another order. A process writes its lines in time order, so its
 * given order holds within each millisecond, and time decides across them.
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
  const left = [...input];
  for (const r of out) {
    const at = r.at ?? 0;
    if (left.some((x) => (x.at ?? 0) < at)) return "(c) time went back";
    // The heads still to come in this millisecond: each writer's first record left.
    const heads = new Map<string, TraceRecord>();
    for (const x of left) if ((x.at ?? 0) === at && !heads.has(writer(x))) heads.set(writer(x), x);
    if (heads.get(writer(r)) !== r) return "(b) not its writer's head";
    for (const h of heads.values()) {
      if ((tieRank[h.event] ?? 6) < (tieRank[r.event] ?? 6)) return `(c) ${r.event}:${writer(r)} went before ${h.event}:${writer(h)}`;
    }
    left.splice(left.indexOf(r), 1);
  }
  return null;
}

/** Every sequence of `n` symbols, each record at the millisecond `at(k)` gives its place. */
function brokenCount(n: number, at: (k: number) => number): { runs: number; broken: number; first: string | null } {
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
      first ??= `${why} in [${input.map((r) => `${r.event}:${writer(r)}@${r.at}`).join(" ")}]`;
    }
    let k = n - 1;
    while (k >= 0 && picks[k] === symbols.length - 1) picks[k--] = 0;
    if (k < 0) return { runs, broken: count, first };
    picks[k]! += 1;
  }
}

test("every sequence of 4 and 5 records in one millisecond keeps the four rules", () => {
  const four = brokenCount(4, () => 7);
  const five = brokenCount(5, () => 7);
  console.log(`one millisecond: 4 records ${four.broken}/${four.runs} broken, 5 records ${five.broken}/${five.runs} broken${four.first ?? five.first ? `; first: ${four.first ?? five.first}` : ""}`);
  expect(four.runs).toBe(6_561);
  expect(five.runs).toBe(59_049);
  expect(four.broken + five.broken).toBe(0);
});

test("every sequence of 4 and 5 records over two milliseconds keeps the four rules", () => {
  // Late and early records interleave: places 0 and 2 at 9 ms, the rest at 8.
  const four = brokenCount(4, (k) => (k === 0 || k === 2 ? 9 : 8));
  const five = brokenCount(5, (k) => (k === 0 || k === 2 ? 9 : 8));
  console.log(`two milliseconds: 4 records ${four.broken}/${four.runs} broken, 5 records ${five.broken}/${five.runs} broken${four.first ?? five.first ? `; first: ${four.first ?? five.first}` : ""}`);
  expect(four.broken + five.broken).toBe(0);
});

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
