// The lock drivers' trace order (lock-trace.ts), on any platform: the Keychain
// and refresh cases that use it run only where their fx runs, but the order
// they hand TLC is pure.
import { expect, test } from "bun:test";
import { lastRecordAt, pastRecords, traceOrder } from "./lock-trace";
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
