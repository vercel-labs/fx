// Deterministic seeded PRNG (Mulberry32) so CI chaos runs are reproducible.

export class SeededRng {
  private state: number;

  constructor(seed: number) {
    this.state = seed >>> 0;
    if (this.state === 0) this.state = 0x6d2b79f5;
  }

  /** Uniform float in `[0, 1)`. */
  next(): number {
    this.state = (this.state + 0x6d2b79f5) >>> 0;
    let t = this.state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  }

  /** Float in `[min, max]`. */
  range(min: number, max: number): number {
    if (max <= min) return min;
    return min + (max - min) * this.next();
  }

  /** Integer in `[min, max]`. */
  int(min: number, max: number): number {
    if (max <= min) return Math.floor(min);
    return Math.floor(this.range(min, max + 1));
  }

  /** Non-negative value `base +/- spread`. */
  jitter(base: number, spread: number): number {
    if (spread <= 0) return Math.max(0, base);
    return Math.max(0, base + (this.next() * 2 - 1) * spread);
  }

  /** Returns true with probability `p` in `[0, 1]`. */
  chance(p: number): boolean {
    if (p <= 0) return false;
    if (p >= 1) return true;
    return this.next() < p;
  }
}

export function scaleMs(ms: number, timeScale: number): number {
  if (ms <= 0) return 0;
  return Math.max(1, Math.round(ms * timeScale));
}
