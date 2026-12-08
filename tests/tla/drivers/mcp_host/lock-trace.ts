// The order of a lock driver's trace, shared by store-lock-budget.test.ts and
// refresh-lease.test.ts. Each merges fx's lock trace lines with the harness's
// own steps (freeze, thaw, kill, a foreign holder), all on the awake clock in
// whole milliseconds, so records often share one. Three rules keep the order
// the one that happened:
//   - one process's records keep the order it wrote them (`traceOrder`);
//   - between processes, a tie goes by what each record is (`tieRank`);
//   - a harness step that comes after processes ended waits until the clock
//     is past their records (`pastRecords`), and a step that lets another
//     process act, such as a thaw or a kill, is noted before it is sent, so
//     neither ties the other way.
import type { TraceRecord } from "./trace";

/**
 * At the same millisecond, between processes: a thaw before the release it
 * lets the thawed holder make; a release, a kill, or a foreign holder's
 * release before a take, since the lock frees before anyone takes it; a
 * freeze before what other processes then do; and a waiter's give-up or
 * go-ahead before a take or a stamp of the lock it gave up on.
 */
export const tieRank: Readonly<Record<string, number>> = {
  thaw: -1,
  kill: 0,
  release: 0,
  foreign_release: 0,
  scribble: 1,
  freeze: 2,
  giveup: 3,
  goahead: 3,
  take: 4,
  foreign: 4,
  stamp: 5,
};

/** Where a kind `tieRank` does not name goes: after all of them. */
const unranked = 6;

/** The harness's own steps. Their `data.p` names the process they act on, which did not write them. */
const harnessSteps: ReadonlySet<string> = new Set(["freeze", "thaw", "kill", "foreign", "foreign_release", "scribble"]);

const rankOf = (r: TraceRecord) => tieRank[r.event] ?? unranked;
const writerOf = (r: TraceRecord) => (harnessSteps.has(r.event) ? "harness" : (r.data as { p?: string } | undefined)?.p);

/**
 * Pure: `records` in trace order, as a new array. By time; within one
 * millisecond, each writer's records form a queue in the order given, and
 * the next record is always the queue head with the lowest `tieRank`, a rank
 * tie going to the head given first. So a writer's records never change
 * order, and between writers the rank decides. A process (`data.p`) writes
 * its own trace lines, which the drivers give in the order it wrote them; the
 * harness writes its steps, in the order it took them.
 *
 * A comparator cannot say this: inside one millisecond its two rules, given
 * order within a writer and rank between writers, can form a cycle, and
 * then a sort gives no order at all.
 */
export function traceOrder(records: readonly TraceRecord[]): TraceRecord[] {
  const byTime = new Map<number, TraceRecord[]>();
  for (const r of records) {
    const at = r.at ?? 0;
    const group = byTime.get(at);
    if (group) group.push(r);
    else byTime.set(at, [r]);
  }
  const out: TraceRecord[] = [];
  for (const at of [...byTime.keys()].sort((a, b) => a - b)) out.push(...mergeWriters(byTime.get(at)!));
  return out;
}

/** Pure: one millisecond's records, as `traceOrder` puts them. */
function mergeWriters(group: readonly TraceRecord[]): TraceRecord[] {
  const queues = new Map<string | undefined, { records: TraceRecord[]; next: number }>();
  for (const r of group) {
    const queue = queues.get(writerOf(r));
    if (queue) queue.records.push(r);
    else queues.set(writerOf(r), { records: [r], next: 0 });
  }
  const given = new Map(group.map((r, k) => [r, k]));
  const out: TraceRecord[] = [];
  while (out.length < group.length) {
    let pick: { records: TraceRecord[]; next: number } | null = null;
    for (const queue of queues.values()) {
      const head = queue.records[queue.next];
      if (head === undefined) continue;
      const best = pick?.records[pick.next];
      if (best === undefined || rankOf(head) < rankOf(best) || (rankOf(head) === rankOf(best) && given.get(head)! < given.get(best)!)) pick = queue;
    }
    out.push(pick!.records[pick!.next]!);
    pick!.next += 1;
  }
  return out;
}

/** Pure: the latest of `times`, the records' milliseconds, or null when there are none. */
export function lastRecordAt(times: readonly number[]): number | null {
  return times.length === 0 ? null : Math.max(...times);
}

/**
 * Waits until the trace's clock, `now()`, is past every one of `times`: the
 * records of processes that have ended. A harness step taken next then gets
 * a later millisecond than all of them, as it came after them. With no
 * records it returns at once. A thaw at a waiter's give-up millisecond once
 * sorted the holder's release before that give-up: "VIOLATES
 * broken=NoGiveUpOnLiveHolder".
 */
export async function pastRecords(times: readonly number[], now: () => number): Promise<void> {
  const last = lastRecordAt(times);
  if (last === null) return;
  while (now() <= last) await Bun.sleep(1);
}
