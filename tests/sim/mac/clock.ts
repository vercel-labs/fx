// The clock of the Mac box: a file that fx (clock.c), the fake model, and the
// box itself share. Box time is real time plus `extra`.
import { dlopen } from "bun:ffi";
import { existsSync, writeFileSync } from "node:fs";

const { symbols } = dlopen("libSystem.B.dylib", { clock_gettime_nsec_np: { args: ["u32"], returns: "u64" } });
const fast = BigInt(process.env.SIM_SPEED ?? 100);
const uptime = () => BigInt(symbols.clock_gettime_nsec_np(8)); // CLOCK_UPTIME_RAW

export class Clock {
  // turn (odd while a change is not finished), since, extra, speed
  private readonly at: BigInt64Array;
  constructor(readonly file: string) {
    if (!existsSync(file)) writeFileSync(file, new Uint8Array(new BigInt64Array([0n, uptime(), 0n, 1n]).buffer));
    const bytes = Bun.mmap(file, { shared: true });
    this.at = new BigInt64Array(bytes.buffer, bytes.byteOffset, 4);
  }

  private extra(): bigint {
    for (;;) {
      const [turn, since, extra, speed] = [0, 1, 2, 3].map((i) => Atomics.load(this.at, i)) as [bigint, bigint, bigint, bigint];
      if (turn % 2n === 0n && turn === Atomics.load(this.at, 0)) return extra + (uptime() - since) * (speed - 1n);
    }
  }

  /// Milliseconds since 1970, in box time.
  now(): number { return Date.now() + Number(this.extra() / 1_000_000n); }

  /// From now on, `speed` seconds pass in one real second.
  setSpeed(speed: number) {
    let turn = 0n; // two programs can set it, one at a time
    do turn = Atomics.load(this.at, 0); while (turn % 2n || Atomics.compareExchange(this.at, 0, turn, turn + 1n) !== turn);
    const extra = Atomics.load(this.at, 2) + (uptime() - Atomics.load(this.at, 1)) * (Atomics.load(this.at, 3) - 1n);
    Atomics.store(this.at, 1, uptime());
    Atomics.store(this.at, 2, extra);
    Atomics.store(this.at, 3, BigInt(speed));
    Atomics.add(this.at, 0, 1n);
  }

  async pause(seconds: number) {
    const end = this.now() + seconds * 1000;
    while (this.now() < end) await Bun.sleep(4);
  }

  /// As `pause`, with the time of the box running fast. It says so again each
  /// time, because another program can end its own fast time in between.
  async hurry(seconds: number) {
    const end = this.now() + seconds * 1000;
    while (this.now() < end) { this.runFast(); await Bun.sleep(4); }
    this.normal();
  }

  runFast() { if (Atomics.load(this.at, 3) !== fast) this.setSpeed(Number(fast)); }
  normal() { this.setSpeed(1); }
}
