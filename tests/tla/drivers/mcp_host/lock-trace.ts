// The order of a lock driver's trace, shared by store-lock-budget.test.ts and
// refresh-lease.test.ts. Each merges fx's lock trace lines with the harness's
// own steps (freeze, thaw, kill, a foreign holder), all on the awake clock in
// whole milliseconds, so records often share one. Four rules keep the order
// the one that happened:
//   - one process's records keep the order it wrote them (`traceOrder`);
//   - in one millisecond, the order is one that could have happened, with
//     one owner of the lock at a time and no line from a stopped process,
//     whenever such an order exists (`traceOrder`);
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
const holderOf = (r: TraceRecord) => (r.data as { p?: string } | undefined)?.p;
const writerOf = (r: TraceRecord) => (harnessSteps.has(r.event) ? "harness" : holderOf(r));

/** Kinds that open a hold of the lock, and kinds that end the hold of the process they name. */
const opensHold: ReadonlySet<string> = new Set(["take", "foreign"]);
const endsHold: ReadonlySet<string> = new Set(["release", "kill", "foreign_release"]);

type Holder = string | undefined;

/** What the records so far say: who holds the lock, and which processes are stopped, frozen or killed. */
interface Lock {
  owner: Holder | null;
  stopped: ReadonlySet<Holder>;
}

/** The lock after `r`, whether or not `r` could come now. */
function moved(lock: Lock, r: TraceRecord): Lock {
  const p = holderOf(r);
  let owner = lock.owner;
  if (opensHold.has(r.event)) owner = p;
  else if (endsHold.has(r.event) && owner === p) owner = null;
  let stopped = lock.stopped;
  if (r.event === "freeze" || r.event === "kill") stopped = new Set(stopped).add(p);
  else if (r.event === "thaw" && stopped.has(p)) {
    const copy = new Set(stopped);
    copy.delete(p);
    stopped = copy;
  }
  return { owner, stopped };
}

/**
 * The lock after `r`, or null when `r` could not come now: a hold opened
 * while another holds the lock or a stamp from a process that does not hold
 * it (`OneOwner` in StoreLockBudgetTrace.tla and RefreshLeaseTrace.tla), or
 * a line from a process that is frozen or dead.
 */
function after(lock: Lock, r: TraceRecord): Lock | null {
  const p = holderOf(r);
  if (writerOf(r) !== "harness" && lock.stopped.has(p)) return null;
  if (opensHold.has(r.event) && lock.owner !== null) return null;
  if (r.event === "stamp" && lock.owner !== p) return null;
  return moved(lock, r);
}

/**
 * Pure: `records` in trace order, as a new array. By time; within one
 * millisecond, each writer's records keep the order given, and of the
 * orders that keep it, the first by rank (`tieRank`) and then by place in
 * the input in which every record could have come: one owner of the lock at
 * a time, and no line from a process while it is frozen or after its kill.
 * When no order could, the first by rank and place alone. A process
 * (`data.p`) writes its own trace lines, which the drivers give in the order
 * it wrote them; the harness writes its steps, in the order it took them.
 *
 * So a hold that ends in its millisecond opens before one that lasts past
 * it, whatever the input order, and a freeze or a kill comes after the lines
 * its process wrote in that millisecond, as the harness notes a freeze after
 * the stop. When some order of a millisecond fits the lock, the output is
 * one, so the coarse stamps cannot make a false `OneOwner`.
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
  let lock: Lock = { owner: null, stopped: new Set() };
  const out: TraceRecord[] = [];
  for (const at of [...byTime.keys()].sort((a, b) => a - b)) {
    const merged = mergeWriters(byTime.get(at)!, lock);
    out.push(...merged.order);
    lock = merged.lock;
  }
  return out;
}

type Queue = { r: TraceRecord; given: number }[];

/** Pure: one millisecond's records as `traceOrder` puts them, from `lock`, and the lock after them. */
function mergeWriters(group: readonly TraceRecord[], lock: Lock): { order: TraceRecord[]; lock: Lock } {
  const byWriter = new Map<Holder, Queue>();
  group.forEach((r, given) => {
    const queue = byWriter.get(writerOf(r));
    if (queue) queue.push({ r, given });
    else byWriter.set(writerOf(r), [{ r, given }]);
  });
  const queues = [...byWriter.values()];
  const next = queues.map(() => 0);
  // The writer whose head comes first by rank and then place.
  const bestHead = () => {
    let best = -1;
    for (let w = 0; w < queues.length; w++) {
      const head = queues[w]![next[w]!];
      if (head === undefined) continue;
      const top = best < 0 ? undefined : queues[best]![next[best]!]!;
      if (top === undefined || rankOf(head.r) < rankOf(top.r) || (rankOf(head.r) === rankOf(top.r) && head.given < top.given)) best = w;
    }
    return best;
  };
  // The first order by rank and place alone, and whether every record in it could come.
  const plain = () => {
    next.fill(0);
    const order: TraceRecord[] = [];
    let now = lock;
    let fits = true;
    for (let w = bestHead(); w >= 0; w = bestHead()) {
      const r = queues[w]![next[w]!]!.r;
      next[w]! += 1;
      order.push(r);
      const lockAfter = fits ? after(now, r) : null;
      fits = lockAfter !== null;
      now = lockAfter ?? moved(now, r);
    }
    next.fill(0);
    return { order, lock: now, fits };
  };
  // Most milliseconds fit as they are, and the search below would take the same path first.
  const first = plain();
  if (first.fits) return { order: first.order, lock: first.lock };

  // The writers with records left, first by their heads' rank and then place.
  const heads = () =>
    queues
      .map((_, w) => w)
      .filter((w) => next[w]! < queues[w]!.length)
      .sort((a, b) => {
        const x = queues[a]![next[a]!]!;
        const y = queues[b]![next[b]!]!;
        return rankOf(x.r) - rankOf(y.r) || x.given - y.given;
      });

  // Depth first, best head first. The lock depends only on how far each
  // queue has gone, so a place from which no order could finish is never
  // tried twice.
  const order: TraceRecord[] = [];
  const dead = new Set<string>();
  const frames: { lock: Lock; options: number[]; tried: number }[] = [{ lock, options: heads(), tried: 0 }];
  for (;;) {
    const frame = frames[frames.length - 1]!;
    if (order.length === group.length) return { order, lock: frame.lock };
    let step: { w: number; lock: Lock } | null = null;
    while (step === null && frame.tried < frame.options.length) {
      const w = frame.options[frame.tried++]!;
      const lockAfter = after(frame.lock, queues[w]![next[w]!]!.r);
      if (lockAfter === null) continue;
      next[w]! += 1;
      if (dead.has(next.join())) next[w]! -= 1;
      else step = { w, lock: lockAfter };
    }
    if (step !== null) {
      order.push(queues[step.w]![next[step.w]! - 1]!.r);
      frames.push({ lock: step.lock, options: heads(), tried: 0 });
      continue;
    }
    dead.add(next.join());
    frames.pop();
    // No order could: the first by rank and place alone.
    if (frames.length === 0) return { order: first.order, lock: first.lock };
    const parent = frames[frames.length - 1]!;
    next[parent.options[parent.tried - 1]!]! -= 1;
    order.pop();
  }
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
