// The order of a lock driver's trace, shared by store-lock-budget.test.ts and
// refresh-lease.test.ts. Each merges fx's lock trace lines with the harness's
// own steps (freeze, thaw, kill, a foreign holder), all on the awake clock in
// whole milliseconds, so records often share one. Four rules keep the order
// the one that happened:
//   - one process's records keep the order it wrote them (`traceOrder`);
//   - in one millisecond, the order is one that could have happened, with
//     one owner of the lock at a time and no line from a frozen or killed
//     process, whenever such an order exists and the search finds it within
//     `searchBudget` steps (`traceOrder`);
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

export type Holder = string | undefined;

/**
 * What the records so far say: who holds the lock, which processes are
 * frozen, and which are killed. A thaw ends a freeze, never a kill: a killed
 * process writes nothing again.
 */
export interface Lock {
  owner: Holder | null;
  frozen: ReadonlySet<Holder>;
  killed: ReadonlySet<Holder>;
}

/**
 * A text that is the same for two locks exactly when they are the same:
 * the owner, with no one (null) and no name (undefined) told apart from
 * each other and from every name, and the frozen and killed processes.
 * Each name has its length first, so no name can run into what follows;
 * the two sets, almost always empty, add only their ends then.
 * lock-trace.test.ts checks this directly.
 */
export function lockKey(lock: Lock): string {
  const name = (p: Holder | null) => {
    const text = p === null ? "" : p === undefined ? "?" : `=${p}`;
    return `${text.length}:${text}`;
  };
  const names = (set: ReadonlySet<Holder>) => (set.size === 0 ? "" : [...set].map(name).sort().join(""));
  return `${name(lock.owner)}|${names(lock.frozen)}|${names(lock.killed)}`;
}

/** The lock after `r`, whether or not `r` could come now. */
function moved(lock: Lock, r: TraceRecord): Lock {
  const p = holderOf(r);
  let owner = lock.owner;
  if (opensHold.has(r.event)) owner = p;
  else if (endsHold.has(r.event) && owner === p) owner = null;
  // Most lines change nothing; a lock is never changed in place, so it can be shared.
  if (owner === lock.owner && r.event !== "freeze" && r.event !== "thaw" && r.event !== "kill") return lock;
  let { frozen, killed } = lock;
  if (r.event === "freeze") frozen = new Set(frozen).add(p);
  else if (r.event === "thaw" && frozen.has(p)) {
    const copy = new Set(frozen);
    copy.delete(p);
    frozen = copy;
  } else if (r.event === "kill") killed = new Set(killed).add(p);
  return { owner, frozen, killed };
}

/**
 * The lock after `r`, or null when `r` could not come now: a hold opened
 * while another holds the lock or a stamp from a process that does not hold
 * it (`OneOwner` in StoreLockBudgetTrace.tla and RefreshLeaseTrace.tla), or
 * a line from a process that is frozen or dead.
 */
function after(lock: Lock, r: TraceRecord): Lock | null {
  const p = holderOf(r);
  if (writerOf(r) !== "harness" && (lock.frozen.has(p) || lock.killed.has(p))) return null;
  if (opensHold.has(r.event) && lock.owner !== null) return null;
  if (r.event === "stamp" && lock.owner !== p) return null;
  return moved(lock, r);
}

/**
 * Pure but for `warn`: `records` in trace order, as a new array. By time;
 * within one millisecond, each writer's records keep the order given, and
 * of the orders that keep it, the first by rank (`tieRank`) and then by
 * place in the input in which every record could have come: one owner of
 * the lock at a time, and no line from a process while it is frozen or
 * after its kill. When no order could, or the search runs out of
 * `searchBudget` steps, the first by rank and place alone; running out
 * also calls `warn`, by default a line on stderr, naming the millisecond.
 * A process (`data.p`) writes its own trace lines, which the drivers give
 * in the order it wrote them; the harness writes its steps, in the order
 * it took them.
 *
 * So a hold that ends in its millisecond opens before one that lasts past
 * it, whatever the input order, and a freeze or a kill comes after the lines
 * its process wrote in that millisecond, as the harness notes a freeze after
 * the stop. When some order of a millisecond fits the lock, the output is
 * one, so the coarse stamps cannot make a false `OneOwner`, unless the
 * search runs out of steps first, which `warn` reports. Each millisecond is
 * chosen on its own: when processes and the harness's foreign holds use
 * distinct names, as both drivers' do, every fitting order of a millisecond
 * leaves the same lock, so the choice cannot spoil the next millisecond.
 * With a shared name, or none, two fitting orders can leave different
 * owners, and the next millisecond may then fit no order.
 *
 * A comparator cannot say this: inside one millisecond its two rules, given
 * order within a writer and rank between writers, can form a cycle, and
 * then a sort gives no order at all.
 */
export function traceOrder(records: readonly TraceRecord[], warn: (line: string) => void = (line) => console.error(line)): TraceRecord[] {
  const byTime = new Map<number, TraceRecord[]>();
  for (const r of records) {
    const at = r.at ?? 0;
    const group = byTime.get(at);
    if (group) group.push(r);
    else byTime.set(at, [r]);
  }
  let lock: Lock = { owner: null, frozen: new Set(), killed: new Set() };
  const out: TraceRecord[] = [];
  for (const at of [...byTime.keys()].sort((a, b) => a - b)) {
    const merged = mergeWriters(byTime.get(at)!, lock);
    if (merged.outOfBudget) {
      warn(`lock-trace: millisecond ${at}: no order that could have happened found in ${searchBudget} search steps; the trace takes the rank order there, so a broken rule at that millisecond may come from the order, not from fx`);
    }
    out.push(...merged.order);
    lock = merged.lock;
  }
  return out;
}

/**
 * The most steps the search takes in one millisecond before it gives the
 * rank order. A millisecond that no order fits can make the search grow
 * with every writer, so a real bug in a crowded run would hang the driver
 * instead of failing it.
 */
export const searchBudget = 100_000;

type Queue = { r: TraceRecord; given: number; free: boolean }[];

/**
 * Pure: one millisecond's records as `traceOrder` puts them, from `lock`,
 * the lock after them, and whether the search ran out of steps.
 */
function mergeWriters(group: readonly TraceRecord[], lock: Lock): { order: TraceRecord[]; lock: Lock; outOfBudget: boolean } {
  const byWriter = new Map<Holder, Queue>();
  group.forEach((r, given) => {
    const queue = byWriter.get(writerOf(r));
    const entry = { r, given, free: false };
    if (queue) queue.push(entry);
    else byWriter.set(writerOf(r), [entry]);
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
  if (first.fits) return { order: first.order, lock: first.lock, outOfBudget: false };

  // A record is free when it fits at every step and changes nothing the
  // search reads: a line that opens, ends, and stamps no hold, from a
  // process that is live and that the harness does not freeze or kill in
  // this millisecond, or the harness's scribble. Such records never decide
  // whether an order fits, so the search does not count them.
  const mayStop = new Set<Holder>([...lock.frozen, ...lock.killed]);
  for (const r of group) if (r.event === "freeze" || r.event === "kill") mayStop.add(holderOf(r));
  for (const queue of queues) {
    for (const entry of queue) {
      const { event } = entry.r;
      if (opensHold.has(event) || endsHold.has(event) || event === "stamp") continue;
      entry.free = writerOf(entry.r) === "harness" ? event === "scribble" : !mayStop.has(holderOf(entry.r));
    }
  }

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

  // Depth first, best head first. Whether an order can finish from a place
  // depends on the records still to come that are not free, and on the lock.
  // The records that have come do not fix the lock: when a process and the
  // harness's foreign hold share a name, or records have none, two orders of
  // the same records can leave different owners (foreign_release:P then
  // take:P leaves P; take:P then foreign_release:P leaves no one). So a place
  // from which no order could finish is keyed by both, how many records that
  // are not free each queue has given and the whole lock, and is never tried
  // twice.
  const counted = queues.map(() => 0);
  const placeKey = (now: Lock) => `${lockKey(now)}#${counted.join()}`;
  const order: TraceRecord[] = [];
  const dead = new Set<string>();
  const frames: { lock: Lock; key: string; options: number[]; tried: number }[] = [{ lock, key: placeKey(lock), options: heads(), tried: 0 }];
  let steps = 0;
  for (;;) {
    const frame = frames[frames.length - 1]!;
    if (order.length === group.length) return { order, lock: frame.lock, outOfBudget: false };
    let step: { w: number; lock: Lock; key: string } | null = null;
    while (step === null && frame.tried < frame.options.length) {
      if (++steps > searchBudget) return { order: first.order, lock: first.lock, outOfBudget: true };
      const w = frame.options[frame.tried++]!;
      const head = queues[w]![next[w]!]!;
      const lockAfter = after(frame.lock, head.r);
      if (lockAfter === null) continue;
      // A free record keeps the key, so it is dead exactly when this place is.
      if (!head.free) counted[w]! += 1;
      const key = placeKey(lockAfter);
      if (dead.has(key)) {
        if (!head.free) counted[w]! -= 1;
        continue;
      }
      next[w]! += 1;
      step = { w, lock: lockAfter, key };
    }
    if (step !== null) {
      order.push(queues[step.w]![next[step.w]! - 1]!.r);
      frames.push({ lock: step.lock, key: step.key, options: heads(), tried: 0 });
      continue;
    }
    dead.add(frame.key);
    frames.pop();
    // No order could: the first by rank and place alone.
    if (frames.length === 0) return { order: first.order, lock: first.lock, outOfBudget: false };
    const parent = frames[frames.length - 1]!;
    const w = parent.options[parent.tried - 1]!;
    next[w]! -= 1;
    if (!queues[w]![next[w]!]!.free) counted[w]! -= 1;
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
