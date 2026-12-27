// Dual-mode network chaos proxy:
// 1. Forward HTTP/HTTPS CONNECT proxy (`reverseTarget` omitted): used for
//    `fake-tls` (with `hostRoutes` mapping e.g. `ai-gateway.vercel.sh:443` to
//    a local TLS server) and `live` (with `allowLive: true` to reach real
//    remote endpoints without TLS MITM). Any unrouted host is refused with 403
//    when `allowLive` is false so offline CI tests can never emit egress.
// 2. Reverse TCP relay (`reverseTarget` set): used for `fake-http` where fx
//    connects directly to `127.0.0.1:<proxyPort>` and every byte flows through
//    the directional `ImpairedPipe` and fault-rule engine.
import { connect as tcpConnect, createServer as createTcpServer, type Server, type Socket } from "node:net";
import { ImpairedPipe } from "./pipe";
import { scaleMs, SeededRng } from "./prng";
import { resolveProfile } from "./profiles";
import type {
  Direction,
  FaultRule,
  HandoffAction,
  LinkProfile,
  SandboxEvent,
  SandboxStats,
} from "./types";

export interface HostTarget {
  host: string;
  port: number;
}

export interface ChaosProxyOptions {
  initialProfile: string | LinkProfile;
  seed?: number;
  timeScale?: number;
  port?: number;
  /** If true, allow CONNECT to real remote hosts not listed in `hostRoutes`. */
  allowLive?: boolean;
  /** Exact `host:port` or `host` overrides (used in `fake-tls` offline mode). */
  hostRoutes?: Record<string, HostTarget>;
  /** When set, operate as a raw TCP reverse proxy to this target (`fake-http`). */
  reverseTarget?: HostTarget;
  faults?: FaultRule[];
  onSleepFx?: (durationMs: number) => void;
  onEvent?: (event: SandboxEvent) => void;
}

interface ActiveConn {
  id: number;
  host: string;
  port: number;
  client: Socket;
  upstream: Socket | null;
  upPipe: ImpairedPipe | null;
  downPipe: ImpairedPipe | null;
  preConnectBuf: Buffer[];
  clientEndedBeforeWire: boolean;
  bytesUp: number;
  bytesDown: number;
  upHeadersSeen: boolean;
  downHeadersSeen: boolean;
  upHeaderBuf: Buffer;
  downHeaderBuf: Buffer;
  blackholed: boolean;
  closed: boolean;
  timers: Set<ReturnType<typeof setTimeout>>;
}

function decodePayload(spec?: string): Buffer {
  if (!spec) return Buffer.alloc(0);
  if (spec.startsWith("hex:")) return Buffer.from(spec.slice(4).replace(/\s+/g, ""), "hex");
  return Buffer.from(spec, "utf8");
}

function sendRst(sock: Socket | null | undefined): void {
  if (!sock || sock.destroyed) return;
  try {
    if (typeof sock.resetAndDestroy === "function") {
      sock.resetAndDestroy();
      return;
    }
  } catch {}
  try {
    sock.destroy();
  } catch {}
}

function sendFin(sock: Socket | null | undefined): void {
  if (!sock || sock.destroyed) return;
  try {
    sock.end();
  } catch {}
}

function statusReason(code: number): string {
  switch (code) {
    case 302:
      return "Found";
    case 403:
      return "Forbidden";
    case 407:
      return "Proxy Authentication Required";
    case 502:
      return "Bad Gateway";
    case 503:
      return "Service Unavailable";
    case 504:
      return "Gateway Timeout";
    default:
      return "Error";
  }
}

export class ChaosProxy {
  readonly seed: number;
  readonly timeScale: number;
  readonly events: SandboxEvent[] = [];
  readonly rng: SeededRng;

  private readonly allowLive: boolean;
  private readonly hostRoutes: Record<string, HostTarget>;
  private readonly reverseTarget: HostTarget | null;
  private readonly faults: FaultRule[];
  private readonly firedFaults = new Set<number>();
  private readonly onSleepFx?: (durationMs: number) => void;
  private readonly onEvent?: (event: SandboxEvent) => void;
  private readonly startedAt = Date.now();
  private readonly active = new Map<number, ActiveConn>();
  private server: Server | null = null;
  private _port = 0;
  private _profile: LinkProfile;
  private nextConnId = 1;
  private nextSeq = 1;
  private stopped = false;

  private stats: SandboxStats = {
    connectionsTotal: 0,
    connectionsActive: 0,
    connectRejected: 0,
    connectStalls: 0,
    bytesUp: 0,
    bytesDown: 0,
    rstSent: 0,
    finSent: 0,
    blackholes: 0,
    phaseSwitches: 0,
    stallsTriggered: 0,
    sleepCount: 0,
    sleepTotalMs: 0,
    upstreamRequests: 0,
    upstreamModelRequests: 0,
    rssStartKiB: null,
    rssPeakKiB: null,
    rssEndKiB: null,
    vszStartKiB: null,
    vszPeakKiB: null,
    vszEndKiB: null,
    fdStart: null,
    fdEnd: null,
    traceNetworkCalls: null,
    traceNetSteps: null,
  };

  constructor(opts: ChaosProxyOptions) {
    this.seed = opts.seed ?? 42;
    this.timeScale = opts.timeScale ?? 1;
    this.rng = new SeededRng(this.seed);
    this._profile = resolveProfile(opts.initialProfile);
    this.allowLive = opts.allowLive ?? false;
    this.hostRoutes = { ...(opts.hostRoutes ?? {}) };
    this.reverseTarget = opts.reverseTarget ?? null;
    this.faults = [...(opts.faults ?? [])];
    this.onSleepFx = opts.onSleepFx;
    this.onEvent = opts.onEvent;
    this._port = opts.port ?? 0;
  }

  get port(): number {
    return this._port;
  }

  get url(): string {
    return `http://127.0.0.1:${this._port}`;
  }

  get currentProfile(): LinkProfile {
    return this._profile;
  }

  addFault(rule: FaultRule): void {
    this.faults.push(rule);
  }

  record(ev: Omit<SandboxEvent, "seq" | "tMs">): void {
    const full: SandboxEvent = {
      seq: this.nextSeq++,
      tMs: Date.now() - this.startedAt,
      ...ev,
    };
    this.events.push(full);
    this.onEvent?.(full);
  }

  snapshotStats(): SandboxStats {
    return { ...this.stats, connectionsActive: this.active.size };
  }

  async start(): Promise<void> {
    this.server = createTcpServer((client) => this.handleIncoming(client));
    await new Promise<void>((resolve, reject) => {
      this.server!.once("error", reject);
      this.server!.listen(this._port, "127.0.0.1", () => {
        const addr = this.server!.address();
        if (addr && typeof addr === "object") this._port = addr.port;
        resolve();
      });
    });
    this.record({
      type: "start",
      profile: this._profile.name,
      detail: this.reverseTarget
        ? `reverse->${this.reverseTarget.host}:${this.reverseTarget.port}`
        : `connect allowLive=${this.allowLive}`,
    });
  }

  async stop(): Promise<void> {
    this.stopped = true;
    for (const conn of [...this.active.values()]) {
      this.cleanupConn(conn, true);
    }
    this.active.clear();
    if (this.server) {
      await new Promise<void>((resolve) => this.server!.close(() => resolve()));
      this.server = null;
    }
  }

  switchProfile(spec: string | LinkProfile, onExisting: HandoffAction = "keep"): void {
    const prev = this._profile.name;
    this._profile = resolveProfile(spec);
    this.stats.phaseSwitches += 1;
    this.record({
      type: "profile_switch",
      profile: this._profile.name,
      detail: `${prev}->${this._profile.name} onExisting=${onExisting} active=${this.active.size}`,
    });
    if (onExisting === "keep") return;
    for (const conn of [...this.active.values()]) {
      this.applyHandoff(conn, onExisting);
    }
  }

  dropAll(how: "rst" | "fin" = "rst"): number {
    const list = [...this.active.values()];
    this.record({ type: "drop_all", detail: `how=${how} count=${list.length}` });
    for (const conn of list) {
      this.applyHandoff(conn, how);
    }
    return list.length;
  }

  blackholeAll(durationMs = 0): number {
    const list = [...this.active.values()];
    this.record({ type: "blackhole_all", detail: `durationMs=${durationMs} count=${list.length}` });
    for (const conn of list) {
      this.stats.blackholes += 1;
      if (durationMs <= 0) conn.blackholed = true;
      conn.upPipe?.blackhole(durationMs);
      conn.downPipe?.blackhole(durationMs);
    }
    return list.length;
  }

  private applyHandoff(conn: ActiveConn, action: HandoffAction): void {
    if (conn.closed) return;
    switch (action) {
      case "keep":
        return;
      case "rst":
        this.stats.rstSent += 1;
        this.cleanupConn(conn, true);
        return;
      case "fin":
        this.stats.finSent += 1;
        this.cleanupConn(conn, false);
        return;
      case "blackhole":
        this.stats.blackholes += 1;
        conn.blackholed = true;
        conn.upPipe?.blackhole(0);
        conn.downPipe?.blackhole(0);
        return;
      case "half-close-up":
        this.stats.finSent += 1;
        sendFin(conn.upstream);
        conn.upPipe?.close();
        return;
      case "half-close-down":
        this.stats.finSent += 1;
        sendFin(conn.client);
        conn.downPipe?.close();
        return;
    }
  }

  private setConnTimer(conn: ActiveConn, fn: () => void, ms: number): void {
    const t = setTimeout(() => {
      conn.timers.delete(t);
      if (!conn.closed && !this.stopped) fn();
    }, Math.max(0, ms));
    conn.timers.add(t);
  }

  private cleanupConn(conn: ActiveConn, hardRst: boolean): void {
    if (conn.closed) return;
    conn.closed = true;
    for (const t of conn.timers) clearTimeout(t);
    conn.timers.clear();
    conn.upPipe?.close();
    conn.downPipe?.close();
    if (hardRst) {
      sendRst(conn.client);
      sendRst(conn.upstream);
    } else {
      sendFin(conn.client);
      sendFin(conn.upstream);
    }
    this.active.delete(conn.id);
    this.record({
      type: "conn_close",
      connId: conn.id,
      host: `${conn.host}:${conn.port}`,
      detail: `hard=${hardRst} up=${conn.bytesUp} down=${conn.bytesDown}`,
    });
  }

  private handleIncoming(client: Socket): void {
    if (this.stopped) {
      sendRst(client);
      return;
    }
    const id = this.nextConnId++;
    this.stats.connectionsTotal += 1;
    const conn: ActiveConn = {
      id,
      host: this.reverseTarget?.host ?? "",
      port: this.reverseTarget?.port ?? 0,
      client,
      upstream: null,
      upPipe: null,
      downPipe: null,
      preConnectBuf: [],
      clientEndedBeforeWire: false,
      bytesUp: 0,
      bytesDown: 0,
      upHeadersSeen: false,
      downHeadersSeen: false,
      upHeaderBuf: Buffer.alloc(0),
      downHeaderBuf: Buffer.alloc(0),
      blackholed: false,
      closed: false,
      timers: new Set(),
    };
    this.active.set(id, conn);
    client.on("error", () => this.cleanupConn(conn, true));
    client.on("close", () => this.cleanupConn(conn, false));

    if (this.reverseTarget) {
      // Keep a single permanent `data` listener (no pause/resume race in Bun)
      // that buffers client bytes until `wirePipes` attaches `upPipe`.
      client.on("data", (chunk: Buffer) => {
        if (conn.closed || conn.blackholed) return;
        if (conn.upPipe) conn.upPipe.push(chunk);
        else conn.preConnectBuf.push(chunk);
      });
      client.on("end", () => {
        if (conn.closed || conn.blackholed) return;
        if (conn.upPipe) conn.upPipe.pushEnd();
        else conn.clientEndedBeforeWire = true;
      });
      this.record({
        type: "conn_open",
        connId: id,
        host: `${conn.host}:${conn.port}`,
        profile: this._profile.name,
      });
      this.openRelay(conn, this.reverseTarget.host, this.reverseTarget.port, false);
      return;
    }

    // Forward CONNECT proxy: buffer the initial HTTP request line + headers,
    // then switch the same permanent listener into relay mode once parsed.
    let head = Buffer.alloc(0);
    let headParsed = false;
    client.on("data", (chunk: Buffer) => {
      if (conn.closed || conn.blackholed) return;
      if (headParsed) {
        if (conn.upPipe) conn.upPipe.push(chunk);
        else conn.preConnectBuf.push(chunk);
        return;
      }
      head = Buffer.concat([head, chunk]);
      const sep = head.indexOf("\r\n\r\n");
      if (sep < 0) {
        if (head.length > 16_384) {
          this.rejectConnect(conn, 400, "head too large");
        }
        return;
      }
      headParsed = true;
      const headerText = head.subarray(0, sep).toString("latin1");
      const leftover = head.subarray(sep + 4);
      if (leftover.length > 0) conn.preConnectBuf.push(leftover);
      this.handleProxyHead(conn, headerText);
    });
    client.on("end", () => {
      if (conn.closed || conn.blackholed) return;
      if (conn.upPipe) conn.upPipe.pushEnd();
      else conn.clientEndedBeforeWire = true;
    });
  }

  private handleProxyHead(conn: ActiveConn, headerText: string): void {
    const firstLine = headerText.split("\r\n", 1)[0] ?? "";
    const parts = firstLine.split(" ");
    const method = parts[0] ?? "";
    const target = parts[1] ?? "";
    if (method !== "CONNECT") {
      this.rejectConnect(conn, 405, `unsupported proxy method ${method}`);
      return;
    }
    let host = target;
    let port = 443;
    if (target.startsWith("[")) {
      const close = target.indexOf("]");
      if (close > 1) {
        host = target.slice(1, close);
        const portStr = target.slice(close + 1).replace(/^:/, "");
        if (portStr) port = Number(portStr) || 443;
      }
    } else {
      const colon = target.lastIndexOf(":");
      if (colon > 0) {
        host = target.slice(0, colon);
        port = Number(target.slice(colon + 1)) || 443;
      }
    }
    conn.host = host;
    conn.port = port;
    this.record({
      type: "conn_connect",
      connId: conn.id,
      host: `${host}:${port}`,
      profile: this._profile.name,
    });

    const route = this.hostRoutes[`${host}:${port}`] ?? this.hostRoutes[host];
    if (!route && !this.allowLive) {
      this.rejectConnect(conn, 403, `egress blocked in offline mode: ${host}:${port}`);
      return;
    }
    const dialHost = route?.host ?? host;
    const dialPort = route?.port ?? port;
    this.openRelay(conn, dialHost, dialPort, true);
  }

  private rejectConnect(conn: ActiveConn, status: number, detail: string, extraHeaders = ""): void {
    if (conn.closed) return;
    this.stats.connectRejected += 1;
    this.record({
      type: "conn_reject",
      connId: conn.id,
      host: `${conn.host}:${conn.port}`,
      detail: `status=${status} ${detail}`,
    });
    const authHeader = status === 407 ? "Proxy-Authenticate: Basic realm=\"sandbox\"\r\n" : "";
    const resp = `HTTP/1.1 ${status} ${statusReason(status)}\r\n${authHeader}${extraHeaders}Content-Length: 0\r\nConnection: close\r\n\r\n`;
    try {
      conn.client.write(resp, () => this.cleanupConn(conn, false));
    } catch {
      this.cleanupConn(conn, true);
    }
  }

  private findOpenFault(conn: ActiveConn): FaultRule | null {
    for (let i = 0; i < this.faults.length; i++) {
      const rule = this.faults[i];
      if ((rule.once ?? true) && this.firedFaults.has(i)) continue;
      if (rule.action !== "stall-open" && rule.action !== "reject-connect" && rule.match.afterBytes !== undefined) continue;
      if (rule.match.direction !== undefined || rule.match.afterBytes !== undefined) continue;
      if (!this.matchesConn(conn, rule)) continue;
      if (rule.once ?? true) this.firedFaults.add(i);
      return rule;
    }
    return null;
  }

  private matchesConn(conn: ActiveConn, rule: FaultRule): boolean {
    const m = rule.match;
    if (m.connIndex !== undefined && conn.id !== m.connIndex) return false;
    if (m.connRange !== undefined && (conn.id < m.connRange[0] || conn.id > m.connRange[1])) return false;
    if (m.hostIncludes !== undefined && !`${conn.host}:${conn.port}`.includes(m.hostIncludes)) return false;
    return true;
  }

  private openRelay(
    conn: ActiveConn,
    dialHost: string,
    dialPort: number,
    isConnect: boolean,
  ): void {
    const openFault = this.findOpenFault(conn);
    if (openFault) {
      this.record({
        type: "fault",
        connId: conn.id,
        host: `${conn.host}:${conn.port}`,
        detail: `id=${openFault.id ?? "-"} action=${openFault.action}`,
      });
      if (openFault.action === "reject-connect") {
        if (isConnect) {
          this.rejectConnect(conn, openFault.status ?? 502, `fault:${openFault.id ?? "reject"}`);
        } else {
          this.stats.rstSent += 1;
          this.cleanupConn(conn, true);
        }
        return;
      }
      if (openFault.action === "rst") {
        this.stats.rstSent += 1;
        this.cleanupConn(conn, true);
        return;
      }
      if (openFault.action === "fin") {
        this.stats.finSent += 1;
        this.cleanupConn(conn, false);
        return;
      }
      if (openFault.action === "blackhole") {
        this.stats.blackholes += 1;
        conn.blackholed = true;
        return;
      }
      if (openFault.action === "stall-open") {
        this.stats.connectStalls += 1;
        const waitMs = scaleMs(openFault.durationMs ?? 5_000, this.timeScale);
        if (waitMs > 0) {
          this.setConnTimer(conn, () => {
            this.dialWithProfile(conn, dialHost, dialPort, isConnect);
          }, waitMs);
        }
        return;
      }
    }

    this.dialWithProfile(conn, dialHost, dialPort, isConnect);
  }

  private dialWithProfile(
    conn: ActiveConn,
    dialHost: string,
    dialPort: number,
    isConnect: boolean,
  ): void {
    if (conn.closed) return;
    const behavior = this._profile.behavior ?? "normal";
    if (behavior === "refused") {
      if (isConnect) {
        this.rejectConnect(conn, 503, "profile=offline-refused");
      } else {
        this.stats.rstSent += 1;
        this.cleanupConn(conn, true);
      }
      return;
    }
    if (behavior === "dns-fail") {
      if (isConnect) {
        this.rejectConnect(conn, 502, "profile=offline-dns");
      } else {
        this.stats.rstSent += 1;
        this.cleanupConn(conn, true);
      }
      return;
    }
    if (behavior === "proxy-auth") {
      if (isConnect) {
        this.rejectConnect(conn, 407, "profile=proxy-auth-required");
      } else {
        this.stats.rstSent += 1;
        this.cleanupConn(conn, true);
      }
      return;
    }
    if (behavior === "captive-portal") {
      if (isConnect) {
        this.rejectConnect(conn, 302, "profile=captive-portal", "Location: http://portal.invalid/login\r\n");
      } else {
        const body = "<html><body>Sign in to Wi-Fi</body></html>";
        try {
          conn.client.write(
            `HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n${body}`,
            () => this.cleanupConn(conn, false),
          );
        } catch {
          this.cleanupConn(conn, true);
        }
      }
      return;
    }
    if (behavior === "blackhole") {
      this.stats.blackholes += 1;
      conn.blackholed = true;
      return;
    }

    const connectDelay = scaleMs(this.rng.jitter(this._profile.rttMs / 2, this._profile.jitterMs / 2), this.timeScale);
    const startDial = () => {
      if (conn.closed || this.stopped) return;
      const upstream = tcpConnect({ host: dialHost, port: dialPort });
      conn.upstream = upstream;

      upstream.once("error", (err) => {
        this.record({
          type: "conn_error",
          connId: conn.id,
          host: `${conn.host}:${conn.port}`,
          detail: err.message,
        });
        if (isConnect && !conn.upPipe) {
          this.rejectConnect(conn, 502, `upstream dial failed: ${err.message}`);
        } else {
          this.cleanupConn(conn, true);
        }
      });

      upstream.once("connect", () => {
        if (conn.closed || this.stopped) {
          sendRst(upstream);
          return;
        }
        if (isConnect) {
          try {
            conn.client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
          } catch {
            this.cleanupConn(conn, true);
            return;
          }
        }
        this.wirePipes(conn, upstream);
      });
    };

    if (connectDelay > 0) {
      this.setConnTimer(conn, startDial, connectDelay);
    } else {
      startDial();
    }
  }

  private wirePipes(conn: ActiveConn, upstream: Socket): void {
    const makeBeforeChunk = (dir: Direction) => (_chunk: Buffer, totalBefore: number) => {
      const nextTotal = totalBefore + _chunk.length;
      return this.checkByteFaults(conn, dir, _chunk, nextTotal);
    };

    conn.upPipe = new ImpairedPipe(upstream, "up", {
      getProfile: () => this._profile,
      rng: this.rng,
      timeScale: this.timeScale,
      beforeChunk: makeBeforeChunk("up"),
      onForward: (bytes) => {
        conn.bytesUp += bytes;
        this.stats.bytesUp += bytes;
      },
      onStall: (durationMs) => {
        this.stats.stallsTriggered += 1;
        this.record({ type: "stall", connId: conn.id, dir: "up", detail: `${durationMs}ms` });
      },
      onObstruction: (durationMs) => {
        this.stats.blackholes += 1;
        this.record({ type: "obstruction", connId: conn.id, dir: "up", detail: `${durationMs}ms` });
      },
    });

    conn.downPipe = new ImpairedPipe(conn.client, "down", {
      getProfile: () => this._profile,
      rng: this.rng,
      timeScale: this.timeScale,
      beforeChunk: makeBeforeChunk("down"),
      onForward: (bytes) => {
        conn.bytesDown += bytes;
        this.stats.bytesDown += bytes;
      },
      onStall: (durationMs) => {
        this.stats.stallsTriggered += 1;
        this.record({ type: "stall", connId: conn.id, dir: "down", detail: `${durationMs}ms` });
      },
      onObstruction: (durationMs) => {
        this.stats.blackholes += 1;
        this.record({ type: "obstruction", connId: conn.id, dir: "down", detail: `${durationMs}ms` });
      },
    });

    upstream.on("data", (chunk: Buffer) => {
      if (conn.closed || conn.blackholed) return;
      conn.downPipe?.push(chunk);
    });
    upstream.on("end", () => {
      if (!conn.closed && !conn.blackholed) conn.downPipe?.pushEnd();
    });
    upstream.on("close", () => {
      if (conn.closed) return;
      if (conn.downPipe?.hasPending) {
        // Wait for buffered response bytes + FIN (e.g. 429/503 with Connection: close)
        // to finish traversing the RTT delay queue before tearing down `conn`.
        conn.downPipe.pushEnd();
        return;
      }
      this.cleanupConn(conn, false);
    });

    const queued = conn.preConnectBuf.splice(0);
    for (const buf of queued) {
      if (buf.length > 0 && !conn.closed && !conn.blackholed) {
        conn.upPipe.push(buf);
      }
    }
    if (conn.clientEndedBeforeWire && !conn.closed && !conn.blackholed) {
      conn.upPipe.pushEnd();
    }
  }

  private checkByteFaults(conn: ActiveConn, dir: Direction, chunk: Buffer, nextTotal: number): boolean {
    if (dir === "up" && !conn.upHeadersSeen) {
      conn.upHeaderBuf = Buffer.concat([conn.upHeaderBuf, chunk.subarray(0, 4096)]);
      if (conn.upHeaderBuf.includes("\r\n\r\n")) conn.upHeadersSeen = true;
    } else if (dir === "down" && !conn.downHeadersSeen) {
      conn.downHeaderBuf = Buffer.concat([conn.downHeaderBuf, chunk.subarray(0, 4096)]);
      if (conn.downHeaderBuf.includes("\r\n\r\n")) conn.downHeadersSeen = true;
    }

    for (let i = 0; i < this.faults.length; i++) {
      const rule = this.faults[i];
      if ((rule.once ?? true) && this.firedFaults.has(i)) continue;
      if (rule.match.direction !== dir) continue;
      if (!this.matchesConn(conn, rule)) continue;
      if (rule.match.afterHttpHeaders && !(dir === "up" ? conn.upHeadersSeen : conn.downHeadersSeen)) continue;
      const threshold = rule.match.afterBytes ?? 1;
      if (nextTotal < threshold) continue;
      if (rule.once ?? true) this.firedFaults.add(i);

      const fire = () => {
        if (conn.closed) return;
        this.record({
          type: "fault",
          connId: conn.id,
          host: `${conn.host}:${conn.port}`,
          dir,
          bytes: nextTotal,
          detail: `id=${rule.id ?? "-"} action=${rule.action}`,
        });
        switch (rule.action) {
          case "rst":
            this.stats.rstSent += 1;
            this.cleanupConn(conn, true);
            break;
          case "fin":
            this.stats.finSent += 1;
            this.cleanupConn(conn, false);
            break;
          case "blackhole":
            this.stats.blackholes += 1;
            if ((rule.durationMs ?? 0) <= 0) conn.blackholed = true;
            conn.upPipe?.blackhole(rule.durationMs ?? 0);
            conn.downPipe?.blackhole(rule.durationMs ?? 0);
            break;
          case "inject-bytes": {
            const payload = decodePayload(rule.payload);
            const targetSock = dir === "down" ? conn.client : conn.upstream;
            if (targetSock && !targetSock.destroyed && targetSock.writable) {
              try {
                targetSock.write(payload);
              } catch {}
            }
            break;
          }
          case "sleep-fx":
            this.onSleepFx?.(rule.durationMs ?? 2_000);
            break;
          default:
            break;
        }
      };

      if (rule.delayMs && rule.delayMs > 0) {
        this.setConnTimer(conn, fire, scaleMs(rule.delayMs, this.timeScale));
      } else {
        fire();
      }
      if (rule.action === "rst" || rule.action === "fin" || (rule.action === "blackhole" && (rule.durationMs ?? 0) <= 0)) {
        return false;
      }
    }
    return true;
  }

  noteSleep(durationMs: number): void {
    this.stats.sleepCount += 1;
    this.stats.sleepTotalMs += durationMs;
  }

  noteUpstreamRequest(isModels: boolean): void {
    if (isModels) this.stats.upstreamModelRequests += 1;
    else this.stats.upstreamRequests += 1;
  }
}
