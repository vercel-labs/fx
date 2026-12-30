// The living room: it starts the box, types commands into it, and controls it
// from outside. Every control is one QEMU option or one QEMU command.
import { existsSync, renameSync, rmSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";

const files = process.env.BOX ?? join(homedir(), ".cache/fx-sim");
const firstSecond = Date.UTC(2027, 0, 4, 10) / 1000;
export type Options = { memoryMb?: number; diskMb?: number; fx?: string };
export type Usage = { peakMb: number; workMs: number; pages?: number };

const sh = (...cmd: string[]) => { const r = Bun.spawnSync(cmd); if (r.exitCode) throw new Error(`${cmd.join(" ")}: ${r.stderr}`); };
const making = new Map<string, Promise<void>>();

export class Box {
  /// The last command, to say where a run got stuck.
  doing = "";
  private lines = "";
  private wake: (() => void)[] = [];
  private qmp!: Socket;
  private qemu!: ReturnType<typeof Bun.spawn>;
  private clock = firstSecond;
  private constructor(private readonly id: string, private readonly memoryMb: number, private readonly diskMb: number, private readonly fx: string) {}

  /// Starts a box from the saved ready moment, which the first call makes.
  static async start({ memoryMb = 512, diskMb = 256, fx = "release" }: Options = {}, id = `${process.pid}`): Promise<Box> {
    const ready = `${files}/ready-${memoryMb}-${diskMb}`;
    if (!making.has(ready)) {
      const maker = new Box(`making-${memoryMb}-${diskMb}`, memoryMb, diskMb, fx);
      const ms = Number(process.env.SIM_READY_TIMEOUT_MS) || 240_000;
      let t: ReturnType<typeof setTimeout> | undefined;
      const build = existsSync(`${ready}.ram`) ? Promise.resolve() : Box.makeReady(ready, memoryMb, diskMb, fx, maker);
      build.catch(() => {});
      making.set(ready, Promise.race([
        build,
        new Promise<never>((_, fail) => { t = setTimeout(() => { if (maker.qemu) void maker.kill().catch(() => {}); fail(new Error(`makeReady timed out after ${ms} ms`)); }, ms); }),
      ]).catch((err) => { making.delete(ready); throw err; }).finally(() => clearTimeout(t)));
    }
    await making.get(ready);
    const box = new Box(id, memoryMb, diskMb, fx);
    sh("cp", "--sparse=always", `${ready}.data`, box.file("data"));
    await box.powerOn();
    return box;
  }

  private static async makeReady(ready: string, memoryMb: number, diskMb: number, fx: string, box = new Box(`making-${memoryMb}-${diskMb}`, memoryMb, diskMb, fx)) {
    sh("truncate", "-s", `${diskMb}M`, `${ready}.data`);
    sh("mkfs.ext4", "-q", `${ready}.data`);
    sh("qemu-img", "create", "-q", "-f", "qcow2", "-b", `${files}/system.img`, "-F", "raw", `${ready}.system`);
    await box.qemuStart(`${ready}.system`, `${ready}.data`);
    await box.until("BOX-READY\n");
    await box.run("cat /usr/bin/bun /usr/bin/tmux /usr/bin/git > /dev/null; bun --version; tmux -V; git --version; sync");
    await box.control("migrate", { uri: `file:${ready}.ram.part` });
    while ((await box.control("query-migrate")).return.status !== "completed") await Bun.sleep(50);
    await box.kill();
    renameSync(`${ready}.ram.part`, `${ready}.ram`);
  }

  private file(name: string) { return `${files}/run-${this.id}-${name}`; }

  // `icount` makes the clock jump over every wait. An HPET timer makes each
  // jump about 30 times slower, so the box has none.
  private async qemuStart(system: string, data: string, from?: string) {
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
    while (!existsSync(sock) && qemu.exitCode === null) await Bun.sleep(5);
    this.qmp = connect(sock);
    const connected = await new Promise<boolean>((done) => { this.qmp.once("connect", () => done(true)); this.qmp.once("error", () => done(false)); });
    if (!connected) throw new Error(`the box did not start: ${await new Response(qemu.stderr as ReadableStream).text()}`);
    await this.control("qmp_capabilities");
    // Text typed before the saved memory is loaded would be lost.
    while (from && (await this.control("query-status")).return.status !== "running") await Bun.sleep(5);
  }

  private wakeAll() { for (const w of this.wake.splice(0)) w(); }

  private async until(text: string) {
    while (!this.lines.includes(text)) {
      if (this.qemu.exitCode !== null || this.lines.includes("Kernel panic")) throw new Error(`the box stopped: ${this.lines.slice(-500)}`);
      await new Promise<void>((done) => this.wake.push(done));
    }
  }

  /// Runs one shell command inside the box.
  async run(command: string): Promise<{ out: string; code: number }> {
    this.doing = command;
    this.lines = "";
    (this.qemu.stdin as any).write(command.replaceAll("\n", " ") + "\n");
    (this.qemu.stdin as any).flush();
    await this.until("BOX-DONE ");
    while (!this.lines.slice(this.lines.lastIndexOf("BOX-DONE ")).includes("\n")) await new Promise<void>((done) => this.wake.push(done));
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
  control(execute: string, args: object = {}): Promise<any> {
    return new Promise((done, fail) => {
      const ended = () => fail(new Error(`the box stopped before it answered ${execute}`));
      if (this.qemu.exitCode !== null) return ended();
      this.qmp.once("close", ended);
      let text = "";
      const read = (d: Buffer) => {
        text += d;
        for (const line of text.split("\n")) {
          let m; try { m = JSON.parse(line); } catch { continue; }
          if ("return" in m || "error" in m) { this.qmp.off("data", read); this.qmp.off("close", ended); return done(m); }
        }
      };
      this.qmp.on("data", read);
      this.qmp.write(JSON.stringify({ execute, arguments: args }) + "\n");
    });
  }

  /// Milliseconds since 1970, as the box sees it.
  async now(): Promise<number> { return Number((await this.run("date +%s%3N")).out); }

  unplugDisk() { return this.control("device_del", { id: "data-disk" }); }

  private async kill() { this.qemu.kill(9); await this.qemu.exited; }

  /// The power goes: what was not saved to the disk is gone. The disk stays.
  async cutPower() { this.clock = Math.ceil(await this.now().catch(() => this.clock * 1000) / 1000) + 60; await this.kill(); }

  async powerOn() {
    const ready = `${files}/ready-${this.memoryMb}-${this.diskMb}`;
    sh("cp", `${ready}.system`, this.file("system"));
    await this.qemuStart(this.file("system"), this.file("data"), `${ready}.ram`);
    const { code, out } = await this.run(`date -s @${this.clock} > /dev/null; blockdev --flushbufs /dev/vdb; blockdev --flushbufs /dev/vdc; mount /dev/vdb /data && mkdir -p /fx && mount -o ro /dev/vdc /fx`);
    if (code) throw new Error(`the disks did not mount: ${out}`);
  }

  async stop() { await this.kill(); for (const f of ["data", "system", "qmp"]) rmSync(this.file(f), { force: true }); }
}
