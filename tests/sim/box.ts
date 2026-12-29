// The living room: it starts the box, types commands into it, and controls it
// from outside. Every control is one QEMU option or one QEMU command.
import { existsSync, renameSync, rmSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";

const files = process.env.BOX ?? join(homedir(), ".cache/fx-sim");
const firstSecond = Date.UTC(2027, 0, 4, 10) / 1000;
const defaultTimeoutMs = Number(process.env.SIM_START_TIMEOUT_MS ?? 120_000);
export type Options = { memoryMb?: number; diskMb?: number; fx?: string; signal?: AbortSignal; startTimeoutMs?: number };
export type Usage = { peakMb: number; workMs: number; pages?: number };

const sh = (...cmd: string[]) => { const r = Bun.spawnSync(cmd); if (r.exitCode) throw new Error(`${cmd.join(" ")}: ${r.stderr}`); };
const making = new Map<string, Promise<void>>();

/// Shares one in-flight ready snapshot build and drops it if it fails so retries start fresh.
export function cacheReady(ready: string, build: () => Promise<void>, map = making): Promise<void> {
  if (!map.has(ready)) {
    const p = build().catch((err) => { if (map.get(ready) === p) map.delete(ready); throw err; });
    map.set(ready, p);
  }
  return map.get(ready)!;
}

/// Polls until `step` returns `{ done: true }`, failing on timeout or abort.
export async function waitUntil<T>(
  step: () => Promise<{ done: true; value: T } | { done: false; label?: string }> | { done: true; value: T } | { done: false; label?: string },
  timeoutMs: number,
  what: string,
  signal?: AbortSignal,
  pollMs = 5,
): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  let last = "";
  while (true) {
    if (signal?.aborted) throw new Error(`aborted while waiting for ${what}`);
    const res = await step();
    if (res.done) return res.value;
    if (res.label) last = res.label;
    const left = deadline - Date.now();
    if (left <= 0) throw new Error(`timed out after ${timeoutMs} ms waiting for ${what}${last ? ` (${last})` : ""}`);
    await Bun.sleep(Math.min(pollMs, left));
  }
}

function raceAbort<T>(promise: Promise<T>, signal?: AbortSignal, what = "box start"): Promise<T> {
  if (!signal) return promise;
  if (signal.aborted) { promise.catch(() => {}); return Promise.reject(new Error(`aborted during ${what}`)); }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(new Error(`aborted during ${what}`));
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(
      (v) => { signal.removeEventListener("abort", onAbort); resolve(v); },
      (e) => { signal.removeEventListener("abort", onAbort); reject(e); },
    );
  });
}

export class Box {
  /// The last command, to say where a run got stuck.
  doing = "";
  private lines = "";
  private wake: (() => void)[] = [];
  private qmp?: Socket;
  private qemu?: ReturnType<typeof Bun.spawn>;
  private clock = firstSecond;
  private readonly timeoutMs: number;
  private abortSignal?: AbortSignal;
  private onAbort?: () => void;
  private constructor(private readonly id: string, private readonly memoryMb: number, private readonly diskMb: number, private readonly fx: string, timeoutMs = defaultTimeoutMs) {
    this.timeoutMs = timeoutMs;
  }

  /// Starts a box from the saved ready moment, which the first call makes.
  static async start({ memoryMb = 512, diskMb = 256, fx = "release", signal, startTimeoutMs = defaultTimeoutMs }: Options = {}, id = `${process.pid}`): Promise<Box> {
    const ready = `${files}/ready-${memoryMb}-${diskMb}`;
    const readyPromise = cacheReady(ready, () => existsSync(`${ready}.ram`) ? Promise.resolve() : Box.makeReady(ready, memoryMb, diskMb, fx, startTimeoutMs));
    await raceAbort(readyPromise, signal, "ready snapshot");
    const box = new Box(id, memoryMb, diskMb, fx, startTimeoutMs);
    box.attachAbort(signal);
    try {
      sh("cp", "--sparse=always", `${ready}.data`, box.file("data"));
      await box.powerOn(signal);
      return box;
    } catch (err) {
      await box.stop().catch(() => {});
      throw err;
    }
  }

  private attachAbort(signal?: AbortSignal) {
    if (!signal) return;
    this.abortSignal = signal;
    this.onAbort = () => { void this.kill(); };
    if (signal.aborted) this.onAbort();
    else signal.addEventListener("abort", this.onAbort, { once: true });
  }

  private static async makeReady(ready: string, memoryMb: number, diskMb: number, fx: string, timeoutMs: number) {
    const box = new Box(`making-${memoryMb}-${diskMb}`, memoryMb, diskMb, fx, timeoutMs);
    try {
      sh("truncate", "-s", `${diskMb}M`, `${ready}.data`);
      sh("mkfs.ext4", "-q", `${ready}.data`);
      sh("qemu-img", "create", "-q", "-f", "qcow2", "-b", `${files}/system.img`, "-F", "raw", `${ready}.system`);
      await box.qemuStart(`${ready}.system`, `${ready}.data`);
      await box.until("BOX-READY\n", timeoutMs);
      await box.run("cat /usr/bin/bun /usr/bin/tmux /usr/bin/git > /dev/null; bun --version; tmux -V; git --version; sync");
      await box.control("migrate", { uri: `file:${ready}.ram.part` }, timeoutMs);
      await waitUntil(async () => {
        const status = String((await box.control("query-migrate", {}, timeoutMs)).return?.status ?? "");
        if (status === "failed" || status === "cancelled") throw new Error(`ready snapshot migrate ${status}`);
        return status === "completed" ? { done: true, value: undefined } : { done: false, label: `migrate=${status}` };
      }, timeoutMs, "query-migrate", undefined, 50);
      await box.kill();
      rmSync(box.file("qmp"), { force: true });
      renameSync(`${ready}.ram.part`, `${ready}.ram`);
    } catch (err) {
      await box.kill().catch(() => {});
      rmSync(box.file("qmp"), { force: true });
      for (const ext of ["data", "system", "ram.part"]) rmSync(`${ready}.${ext}`, { force: true });
      throw err;
    }
  }

  private file(name: string) { return `${files}/run-${this.id}-${name}`; }

  // `icount` makes the clock jump over every wait. An HPET timer makes each
  // jump about 30 times slower, so the box has none.
  private async qemuStart(system: string, data: string, from?: string, signal?: AbortSignal) {
    if (signal?.aborted) throw new Error("aborted before qemuStart");
    const sock = this.file("qmp");
    rmSync(sock, { force: true });
    this.lines = "";
    const disk = (name: string, file: string, slot: number, more: string) => ["-drive", `file=${file},if=none,id=${name},${more}`, "-device", `virtio-blk-pci,drive=${name},id=${name}-disk,addr=${slot}`];
    this.qemu = Bun.spawn([
      "setpriv", "--pdeathsig", "KILL", // the box never outlives this program
      "qemu-system-x86_64", "-M", "pc,hpet=off", "-rtc", "clock=vm", "-nodefaults", "-no-reboot", "-display", "none", "-cpu", "max", "-smp", "1", "-m", String(this.memoryMb),
      "-icount", "shift=2,sleep=off",
      "-kernel", `${files}/kernel`, "-append", "root=/dev/vda rw console=ttyS0 quiet loglevel=1 nowatchdog tsc=reliable init=/box/init",
      ...disk("system", system, 4, "format=qcow2"), ...disk("data", data, 5, "format=raw"), ...disk("fx", `${files}/fx-${this.fx}.img`, 6, "format=raw,readonly=on"),
      "-serial", "stdio", "-qmp", `unix:${sock},server=on,wait=off`, ...(from ? ["-incoming", `file:${from}`] : []),
    ], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
    const qemu = this.qemu;
    (async () => {
      const text = new TextDecoder();
      for await (const chunk of qemu.stdout as ReadableStream<Uint8Array>) { this.lines += text.decode(chunk, { stream: true }).replaceAll("\r", ""); this.wakeAll(); }
      this.wakeAll();
    })();
    const deadline = Date.now() + this.timeoutMs;
    await waitUntil(() => (existsSync(sock) || qemu.exitCode !== null) ? { done: true, value: undefined } : { done: false, label: "waiting for qmp socket" }, this.timeoutMs, "QMP socket", signal, 5);
    this.qmp = connect(sock);
    const connected = await raceAbort(new Promise<boolean>((done) => {
      const t = setTimeout(() => { this.qmp?.destroy(); done(false); }, Math.max(1, deadline - Date.now()));
      this.qmp!.once("connect", () => { clearTimeout(t); done(true); });
      this.qmp!.once("error", () => { clearTimeout(t); done(false); });
    }), signal, "QMP connect");
    if (!connected) throw new Error(`the box did not start: ${await new Response(qemu.stderr as ReadableStream).text()}`);
    await this.control("qmp_capabilities", {}, Math.max(1, deadline - Date.now()));
    // Text typed before the saved memory is loaded would be lost.
    if (from) {
      await waitUntil(async () => {
        if (qemu.exitCode !== null) throw new Error(`the box stopped while loading snapshot: ${this.lines.slice(-500)}`);
        const status = String((await this.control("query-status", {}, Math.max(1, deadline - Date.now()))).return?.status ?? "");
        return status === "running" ? { done: true, value: undefined } : { done: false, label: `status=${status}` };
      }, Math.max(1, deadline - Date.now()), "query-status running", signal, 5);
    }
  }

  private wakeAll() { for (const w of this.wake.splice(0)) w(); }

  private waitWake(ms: number, signal?: AbortSignal): Promise<void> {
    return new Promise<void>((done) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        clearTimeout(t);
        const i = this.wake.indexOf(finish);
        if (i >= 0) this.wake.splice(i, 1);
        signal?.removeEventListener("abort", finish);
        done();
      };
      const t = setTimeout(finish, Math.max(1, ms));
      this.wake.push(finish);
      signal?.addEventListener("abort", finish, { once: true });
    });
  }

  private async until(text: string, timeoutMs = this.timeoutMs, signal = this.abortSignal) {
    const deadline = Date.now() + timeoutMs;
    while (!this.lines.includes(text)) {
      if (signal?.aborted) throw new Error(`aborted waiting for ${JSON.stringify(text)}`);
      if (!this.qemu || this.qemu.exitCode !== null || this.lines.includes("Kernel panic")) throw new Error(`the box stopped: ${this.lines.slice(-500)}`);
      const left = deadline - Date.now();
      if (left <= 0) throw new Error(`timed out after ${timeoutMs} ms waiting for ${JSON.stringify(text)}: ${this.lines.slice(-500)}`);
      await this.waitWake(left, signal);
    }
  }

  /// Runs one shell command inside the box.
  async run(command: string): Promise<{ out: string; code: number }> {
    this.doing = command;
    this.lines = "";
    const deadline = Date.now() + this.timeoutMs;
    (this.qemu!.stdin as any).write(command.replaceAll("\n", " ") + "\n");
    (this.qemu!.stdin as any).flush();
    await this.until("BOX-DONE ", this.timeoutMs);
    while (!this.lines.slice(this.lines.lastIndexOf("BOX-DONE ")).includes("\n")) {
      if (this.abortSignal?.aborted) throw new Error("aborted waiting for BOX-DONE newline");
      if (!this.qemu || this.qemu.exitCode !== null) throw new Error(`the box stopped: ${this.lines.slice(-500)}`);
      const left = deadline - Date.now();
      if (left <= 0) throw new Error(`timed out after ${this.timeoutMs} ms waiting for BOX-DONE newline`);
      await this.waitWake(left, this.abortSignal);
    }
    const end = this.lines.lastIndexOf("BOX-DONE ");
    return { out: this.lines.slice(0, end), code: Number(this.lines.slice(end + 9).trim()) };
  }

  /// Reads a file from the box. QEMU drops text when this program is slow to
  /// read more than a pipe holds (64 KB), so it comes in parts of 32 KB.
  async read(path: string): Promise<string> {
    const size = Number((await this.run(`cat ${path} > /tmp/read && gzip -f /tmp/read && wc -c < /tmp/read.gz`)).out);
    const parts: Buffer[] = [];
    for (let at = 0; at < size; at += 24_000) parts.push(Buffer.from((await this.run(`tail -c +${at + 1} /tmp/read.gz | head -c 24000 | base64 -w 0`)).out, "base64"));
    const all = Buffer.concat(parts);
    if (all.length !== size) throw new Error(`read ${all.length} of ${size} bytes of ${path}`);
    return gunzipSync(all).toString();
  }

  async write(path: string, text: string) {
    const all = Buffer.from(text).toString("base64");
    await this.run(`: > ${path}.b64`);
    for (let i = 0; i < all.length; i += 2000) await this.run(`printf %s ${all.slice(i, i + 2000)} >> ${path}.b64`);
    await this.run(`base64 -d ${path}.b64 > ${path}; rm ${path}.b64`);
  }

  async wait(seconds: number) { await this.run(`sleep ${seconds}`); }

  /// Waits, in box time, until the command `test` succeeds.
  async waitFor(test: string, seconds: number, _later = false): Promise<boolean> {
    return (await this.run(`n=0; until ${test}; do n=$((n+1)); [ $n -gt 100 ] && break; sleep ${Math.max(0.3, seconds / 100)}; done; [ $n -le 100 ]`)).code === 0;
  }

  /// The box counts work in instructions, 4 ns for each, so it does not change
  /// with the speed of the machine.
  async usage(): Promise<Usage> {
    const { out } = await this.run("p=$(pgrep -x fx | head -1); awk '/VmHWM/{print $2}' /proc/$p/status; awk '{print $14+$15, $10}' /proc/$p/stat");
    const [peak, ticks, pages] = out.trim().split(/\s+/).map(Number);
    return { peakMb: peak! / 1024, workMs: ticks! * 10, pages: pages! };
  }

  /// Sends one command to QEMU itself.
  control(execute: string, args: object = {}, timeoutMs = this.timeoutMs): Promise<any> {
    return new Promise((done, fail) => {
      const qmp = this.qmp;
      if (!qmp || !this.qemu || this.qemu.exitCode !== null) return fail(new Error(`the box stopped before it answered ${execute}`));
      const cleanup = () => { clearTimeout(t); qmp.off("data", read); qmp.off("close", ended); };
      const ended = () => { cleanup(); fail(new Error(`the box stopped before it answered ${execute}`)); };
      const t = setTimeout(() => { cleanup(); fail(new Error(`the box did not answer ${execute} within ${timeoutMs} ms`)); }, Math.max(1, timeoutMs));
      qmp.once("close", ended);
      let text = "";
      const read = (d: Buffer) => {
        text += d;
        for (const line of text.split("\n")) {
          let m; try { m = JSON.parse(line); } catch { continue; }
          if ("return" in m || "error" in m) { cleanup(); return done(m); }
        }
      };
      qmp.on("data", read);
      qmp.write(JSON.stringify({ execute, arguments: args }) + "\n");
    });
  }

  /// Milliseconds since 1970, as the box sees it.
  async now(): Promise<number> { return Number((await this.run("date +%s%3N")).out); }

  unplugDisk() { return this.control("device_del", { id: "data-disk" }); }

  private async kill() {
    if (this.abortSignal && this.onAbort) { this.abortSignal.removeEventListener("abort", this.onAbort); this.onAbort = undefined; }
    this.qmp?.destroy();
    const qemu = this.qemu;
    this.wakeAll();
    if (!qemu) return;
    try { qemu.kill(9); } catch {}
    await Promise.race([qemu.exited.catch(() => {}), Bun.sleep(5_000)]);
  }

  /// The power goes: what was not saved to the disk is gone. The disk stays.
  async cutPower() { this.clock = Math.ceil(await this.now().catch(() => this.clock * 1000) / 1000) + 60; await this.kill(); }

  async powerOn(signal = this.abortSignal) {
    const ready = `${files}/ready-${this.memoryMb}-${this.diskMb}`;
    sh("cp", `${ready}.system`, this.file("system"));
    await this.qemuStart(this.file("system"), this.file("data"), `${ready}.ram`, signal);
    const { code, out } = await this.run(`date -s @${this.clock} > /dev/null; blockdev --flushbufs /dev/vdb; blockdev --flushbufs /dev/vdc; mount /dev/vdb /data && mkdir -p /fx && mount -o ro /dev/vdc /fx`);
    if (code) throw new Error(`the disks did not mount: ${out}`);
  }

  async stop() { await this.kill(); for (const f of ["data", "system", "qmp"]) rmSync(this.file(f), { force: true }); }
}
