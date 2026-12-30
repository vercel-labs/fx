// Directional byte-level network impairment pipe.
// Models one-way propagation delay (RTT/2), symmetric jitter, token-bucket
// bandwidth throttling in MTU-sized segments, random micro-stall bursts,
// periodic LEO handover spikes, periodic obstruction windows, and explicit
// blackhole/pause states.
import type { Socket } from "node:net";
import { scaleMs, type SeededRng } from "./prng";
import type { Direction, LinkProfile } from "./types";

const MTU_SEGMENT_BYTES = 1_400;

export interface PipeCallbacks {
  getProfile: () => LinkProfile;
  rng: SeededRng;
  timeScale: number;
  onForward?: (bytes: number, chunk: Buffer) => void;
  onStall?: (durationMs: number) => void;
  onObstruction?: (durationMs: number) => void;
  /** Called before emitting a chunk; return false to halt forwarding (e.g. RST fired). */
  beforeChunk?: (chunk: Buffer, totalBefore: number) => boolean;
}

interface QueuedItem {
  chunk: Buffer;
  end?: false;
}
interface QueuedEnd {
  end: true;
}

export class ImpairedPipe {
  private readonly dst: Socket;
  private readonly dir: Direction;
  private readonly cb: PipeCallbacks;
  private readonly queue: (QueuedItem | QueuedEnd)[] = [];
  private timer: ReturnType<typeof setTimeout> | null = null;
  private blackholeUntil = 0;
  private blackholedForever = false;
  private closed = false;
  private totalBytes = 0;
  private nextAllowedAt = 0;
  private lastHandoverAt = Date.now();
  private lastObstructionAt = Date.now();
  private unblockedAt = 0;

  constructor(dst: Socket, dir: Direction, cb: PipeCallbacks) {
    this.dst = dst;
    this.dir = dir;
    this.cb = cb;
  }

  get bytesForwarded(): number {
    return this.totalBytes;
  }

  get hasPending(): boolean {
    return !this.closed && !this.blackholedForever && (this.queue.length > 0 || this.timer !== null);
  }

  push(data: Buffer): void {
    if (this.closed || this.blackholedForever || data.length === 0) return;
    const profile = this.cb.getProfile();
    const kbps = this.dir === "up" ? profile.upKbps : profile.downKbps;
    // Slice into MTU-sized segments only when throttling or stalling so
    // bandwidth caps and mid-upload cutoffs behave like packetized TCP.
    if (kbps > 0 || (profile.stallProb ?? 0) > 0) {
      for (let off = 0; off < data.length; off += MTU_SEGMENT_BYTES) {
        this.queue.push({ chunk: data.subarray(off, Math.min(off + MTU_SEGMENT_BYTES, data.length)) });
      }
    } else {
      this.queue.push({ chunk: data });
    }
    this.schedule();
  }

  pushEnd(): void {
    if (this.closed || this.blackholedForever) return;
    if (this.queue.length > 0 && this.queue[this.queue.length - 1].end) return;
    this.queue.push({ end: true });
    this.schedule();
  }

  /**
   * Drop/freeze bytes for `durationMs` (0 = forever). When `dropQueued` is true
   * and `durationMs === 0`, queued bytes are discarded immediately.
   */
  blackhole(durationMs = 0): void {
    if (this.closed) return;
    if (durationMs <= 0) {
      this.blackholedForever = true;
      this.queue.length = 0;
      this.clearTimer();
      return;
    }
    const scaled = scaleMs(durationMs, this.cb.timeScale);
    this.blackholeUntil = Math.max(this.blackholeUntil, Date.now() + scaled);
    this.unblockedAt = Math.max(this.unblockedAt, this.blackholeUntil);
    this.clearTimer();
    this.schedule();
  }

  /** Cancel a timed blackhole or reset stall state after a link switch. */
  resume(): void {
    if (this.closed || this.blackholedForever) return;
    this.blackholeUntil = 0;
    this.unblockedAt = 0;
    this.clearTimer();
    this.schedule();
  }

  close(): void {
    this.closed = true;
    this.queue.length = 0;
    this.clearTimer();
  }

  private clearTimer(): void {
    if (this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
  }

  private computeDelayMs(byteLen: number): number {
    const profile = this.cb.getProfile();
    const now = Date.now();
    const ts = this.cb.timeScale;

    if (this.blackholeUntil > now) {
      return this.blackholeUntil - now;
    }

    // Periodic obstruction window (e.g. Starlink tree/overpass).
    if (profile.obstructionEveryMs && profile.obstructionEveryMs > 0) {
      const interval = scaleMs(profile.obstructionEveryMs, ts);
      if (now - this.lastObstructionAt >= interval) {
        this.lastObstructionAt = now;
        const dur = scaleMs(
          this.cb.rng.int(profile.obstructionMinMs ?? 1_500, profile.obstructionMaxMs ?? 3_000),
          ts,
        );
        this.blackholeUntil = now + dur;
        this.cb.onObstruction?.(dur);
        return dur;
      }
    }

    // One-way propagation delay + jitter.
    let delay = scaleMs(this.cb.rng.jitter(profile.rttMs / 2, profile.jitterMs / 2), ts);

    // Periodic LEO handover latency spike.
    if (profile.handoverEveryMs && profile.handoverEveryMs > 0 && profile.handoverSpikeMs) {
      const interval = scaleMs(profile.handoverEveryMs, ts);
      if (now - this.lastHandoverAt >= interval) {
        this.lastHandoverAt = now;
        delay += scaleMs(profile.handoverSpikeMs, ts);
      }
    }

    // Random micro-stall burst (models packet loss + TCP retransmit pause).
    if (byteLen > 0 && profile.stallProb && this.cb.rng.chance(profile.stallProb)) {
      const stall = scaleMs(
        this.cb.rng.int(profile.stallMinMs ?? 100, profile.stallMaxMs ?? 400),
        ts,
      );
      delay += stall;
      this.cb.onStall?.(stall);
    }

    // Bandwidth serialization time (note: we intentionally do NOT compress
    // serialization delay by timeScale < 1 only when > 0, so throughput caps
    // still take observable time; caller tunes promptPaddingBytes or timeScale).
    const kbps = this.dir === "up" ? profile.upKbps : profile.downKbps;
    if (byteLen > 0 && kbps > 0) {
      const txMs = (byteLen * 8) / kbps; // bits / (bits/ms) = ms
      const scaledTx = txMs * Math.min(1, Math.max(0.1, ts));
      delay += scaledTx;
    }

    const earliest = Math.max(now, this.nextAllowedAt, this.unblockedAt);
    const sendAt = Math.max(now + delay, earliest);
    this.nextAllowedAt = sendAt;
    return Math.max(0, Math.round(sendAt - now));
  }

  private schedule(): void {
    if (this.closed || this.blackholedForever || this.timer !== null || this.queue.length === 0) return;
    const head = this.queue[0];
    const delay = head.end ? 0 : this.computeDelayMs(head.chunk.length);
    if (delay <= 0) {
      this.flushOne();
      if (!this.closed && this.queue.length > 0 && this.timer === null) {
        this.timer = setTimeout(() => {
          this.timer = null;
          this.schedule();
        }, 0);
      }
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = null;
      this.flushOne();
      this.schedule();
    }, delay);
  }

  private flushOne(): void {
    if (this.closed || this.blackholedForever || this.queue.length === 0) return;
    const item = this.queue.shift()!;
    if (item.end) {
      if (!this.dst.destroyed) {
        try {
          this.dst.end();
        } catch {}
      }
      return;
    }
    const profile = this.cb.getProfile();
    if (profile.behavior === "blackhole") {
      return;
    }
    if (this.cb.beforeChunk && !this.cb.beforeChunk(item.chunk, this.totalBytes)) {
      this.close();
      return;
    }
    this.totalBytes += item.chunk.length;
    this.cb.onForward?.(item.chunk.length, item.chunk);
    if (!this.dst.destroyed && this.dst.writable) {
      try {
        this.dst.write(item.chunk);
      } catch {}
    }
  }
}
