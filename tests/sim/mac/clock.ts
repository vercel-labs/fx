// The clock of the Mac box: a file that fx (clock.c), the fake model, and the
// box share. Box time is real time plus `extra`, and only the box moves it.
import { dlopen } from "bun:ffi";
import { existsSync, writeFileSync } from "node:fs";

const { symbols: system } = dlopen("libSystem.B.dylib", {
  clock_gettime_nsec_np: { args: ["u32"], returns: "u64" },
  proc_pid_rusage: { args: ["i32", "i32", "ptr"], returns: "i32" },
  proc_pidinfo: { args: ["i32", "i32", "u64", "ptr", "i32"], returns: "i32" },
});
const uptime = () => BigInt(system.clock_gettime_nsec_np(8)); // CLOCK_UPTIME_RAW

/// What macOS counted for one process (struct rusage_info_v4), or nothing when
/// it has ended. A virtual Mac counts no instructions: they are 0.
export function usage(pid: number): { peakBytes: bigint; instructions: bigint } | undefined {
  const all = new BigUint64Array(64); // the first two are an ID
  if (!pid || system.proc_pid_rusage(pid, 4, all)) return;
  return { peakBytes: all[2 + 28]!, instructions: all[2 + 29]! };
}

const threads = new BigUint64Array(512), thread = new Int32Array(28); // struct proc_threadinfo
/// Whether every thread of the process waits for something. A thread that is
/// ready to run, or that waits for the disk, is at work: a slow Mac shows there
/// as no CPU time at all.
export function idle(pid: number): boolean {
  const bytes = pid ? system.proc_pidinfo(pid, 6, 0, threads, threads.byteLength) : 0; // PROC_PIDLISTTHREADS
  for (let i = 0; i < bytes / 8; i++) {
    const known = system.proc_pidinfo(pid, 5, threads[i]!, thread, thread.byteLength) > 0; // PROC_PIDTHREADINFO
    if (known && thread[6] !== 3) return false; // TH_STATE_WAITING
  }
  return true;
}

const second = 1_000_000_000n;

export class Clock {
  // extra, moving, held, woke, and then the end of each wait (clock.c)
  private readonly at: BigInt64Array;
  constructor(file: string) {
    if (!existsSync(file)) writeFileSync(file, new Uint8Array(256 * 8));
    const bytes = Bun.mmap(file, { shared: true });
    this.at = new BigInt64Array(bytes.buffer, bytes.byteOffset, 256);
  }

  /// Milliseconds since 1970, in box time.
  now(): number { return Date.now() + Number(Atomics.load(this.at, 0) / 1_000_000n); }

  /// While the clock moves, each wait looks at it often.
  moving(yes: boolean) { Atomics.store(this.at, 1, yes ? 1n : 0n); }

  /// Moves the clock 0.4 seconds, or to the end of the next wait. It stands
  /// still while a wait that has ended is not awake yet, and 0.3 real seconds
  /// after that, so what the program then sends arrives in time.
  step() {
    if (uptime() - Atomics.load(this.at, 3) < (second * 3n) / 10n) return;
    const now = uptime() + Atomics.load(this.at, 0);
    let to = now + (second * 4n) / 10n;
    for (let i = 4; i < 256; i++) { const end = Atomics.load(this.at, i); if (end && end < to) to = end; }
    if (to > now) Atomics.add(this.at, 0, to - now);
  }

  /// A program that was killed leaves its waits behind.
  forgetWaits() { for (let i = 4; i < 256; i++) Atomics.store(this.at, i, 0n); }

  async pause(seconds: number) {
    const end = uptime() + Atomics.load(this.at, 0) + BigInt(Math.round(seconds * 1e9));
    let slot = 4;
    while (slot < 255 && Atomics.compareExchange(this.at, slot, 0n, end) !== 0n) slot += 1;
    while (uptime() + Atomics.load(this.at, 0) < end) await Bun.sleep(3);
    Atomics.store(this.at, 3, uptime());
    Atomics.store(this.at, slot, 0n);
  }

  /// The fake model holds an answer back, and the box lets that time run fast.
  async hold(seconds: number) {
    Atomics.store(this.at, 2, BigInt(Math.ceil(this.now() + seconds * 1000)));
    await this.pause(seconds);
  }
  /// How many seconds an answer is still held back.
  held(): number { return Math.max(0, (Number(Atomics.load(this.at, 2)) - this.now()) / 1000); }
}
