// The box on a Mac. There is no virtual machine: fx runs on this Mac, with a
// folder, a disk image, a tmux server, a port, and a clock of its own. A
// command names /data, /box and /fx as in the Linux box, and `here` puts them
// under this box's folder. It stops only the processes that it started.
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Options, Usage } from "../box";
import { Clock, ticks, usage } from "./clock";

const tools = process.env.BOX ?? join(homedir(), ".cache/fx-sim"), code = import.meta.dir;
const sh = (...cmd: string[]) => { const r = Bun.spawnSync(cmd); if (r.exitCode) throw new Error(`${cmd.join(" ")}: ${r.stderr}`); return r.stdout.toString().trim(); };
const live = new Set<Box>();
let made = false, ports = 18_400;
process.on("exit", () => { for (const box of live) box.stopNow(); });
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) process.on(signal, () => process.exit(130));

function makeTools() {
  if (made) return;
  made = true;
  mkdirSync(tools, { recursive: true, mode: 0o700 });
  sh("cc", "-O2", "-Wall", "-dynamiclib", "-o", join(tools, "clock.dylib"), join(code, "clock.c"));
}

export class Box {
  doing = "";
  private attached = false;
  private readonly port = ports++;
  private readonly clock: Clock;
  private constructor(private readonly root: string, private image: string) { this.clock = new Clock(join(root, "clock")); }

  /// macOS cannot give one program less memory, so `memoryMb` does nothing.
  static async start({ diskMb = 256, fx = "release" }: Options = {}): Promise<Box> {
    makeTools();
    const build = join(code, "../builds/mac", `${fx}.gz`), root = realpathSync(mkdtempSync("/tmp/fx-sim-"));
    if (!existsSync(build)) throw new Error(`put a Mac build of fx in ${build}`);
    const box = new Box(root, join(root, "disk.dmg"));
    live.add(box);
    for (const folder of ["box/run", "bin", "fx", "data"]) mkdirSync(join(root, folder), { recursive: true });
    writeFileSync(join(root, "fx/fx"), gunzipSync(readFileSync(build)), { mode: 0o755 });
    for (const file of ["model.ts", "images.ts"]) writeFileSync(join(root, "box", file), box.here(readFileSync(join(code, "../image/box", file), "utf8")));
    // tmux with a server of its own, and `date +%s%3N` in box time. perl starts
    // at once also on a slow Mac.
    box.tool("tmux", `TMUX_TMPDIR=${root}/box exec ${sh("which", "tmux")} -u -L box "$@"`);
    box.tool("date", `exec /usr/bin/perl -MTime::HiRes=time -e 'open F, "<", "${root}/clock"; read F, $_, 8; printf "%d\\n", time * 1000 + (unpack "q") / 1e6'`);
    box.tool("bun", `exec ${process.execPath} "$@"`);
    await box.must("hdiutil", "create", "-quiet", "-size", `${diskMb}m`, "-fs", "APFS", "-volname", "fx-sim", box.image);
    await box.powerOn();
    await box.run("date +%s%3N"); // the first start of perl can take a second
    return box;
  }

  private tool(name: string, text: string) { writeFileSync(join(this.root, "bin", name), `#!/bin/sh\n${text}\n`); chmodSync(join(this.root, "bin", name), 0o755); }
  private here(text: string) { return text.replace(/(?<![\w./-])\/(data|box|fx)(?=[/\s;'"`)]|$)/g, `${this.root}/$1`).replaceAll("127.0.0.1:8080", `127.0.0.1:${this.port}`).replaceAll("port: 8080", `port: ${this.port}`); }
  private async must(...cmd: string[]) {
    const p = Bun.spawn(cmd, { stdout: "pipe", stderr: "pipe" });
    if (await p.exited) throw new Error(`${cmd.join(" ")}: ${await new Response(p.stderr).text()}`);
  }

  async run(command: string): Promise<{ out: string; code: number }> {
    this.doing = command;
    const p = Bun.spawn(["/bin/bash", "-c", `exec 2>&1; ${this.here(command)}`], {
      cwd: this.root, stdin: "ignore", stdout: "pipe",
      env: { PATH: `${this.root}/bin:/usr/bin:/bin:/usr/sbin:/sbin`, HOME: this.root, TERM: "xterm-256color", LANG: "en_US.UTF-8", SIM_CLOCK: `${this.root}/clock`, SIM_CLOCK_CODE: `${code}/clock.ts` },
    });
    const out = await new Response(p.stdout).text();
    return { out, code: await p.exited };
  }

  async read(path: string) { return readFileSync(this.here(path), "utf8"); }

  async write(path: string, text: string) {
    let all = this.here(text);
    if (path.endsWith("start.sh")) all = all.replace("env -i ", `env -i DYLD_INSERT_LIBRARIES=${tools}/clock.dylib SIM_CLOCK=${this.root}/clock `);
    writeFileSync(this.here(path), all);
  }

  async now() { return this.clock.now(); }

  /// Lets `seconds` pass, about 100 times faster than real time. The clock moves
  /// in steps, and only while fx and the fake model are idle, so a slow or busy
  /// Mac makes nothing late in box time.
  async wait(seconds: number) {
    const end = this.clock.now() + seconds * 1000, fx = this.fxPid(), model = this.modelPid();
    const work = () => (usage(fx)?.cpu ?? 0n) + (usage(model)?.cpu ?? 0n);
    let worked = work(), then = ticks();
    this.clock.moving(true);
    while (this.clock.now() < end) {
      await Bun.sleep(4);
      const done = work(), now = ticks();
      if ((done - worked) * 4n < now - then) this.clock.step();
      [worked, then] = [done, now];
    }
    this.clock.moving(false);
  }

  /// Looks in real time, so a slow Mac makes nothing late. Time passes in
  /// between only with `later`, or while the fake model holds an answer back.
  async waitFor(test: string, seconds: number, later = false): Promise<boolean> {
    const passed = async () => (await this.run(test)).code === 0;
    const end = this.clock.now() + seconds * 1000, real = Date.now() + 60_000;
    while (!(await passed())) {
      if (this.clock.now() >= end || (!later && Date.now() >= real)) return false;
      const step = later ? 10 : this.clock.held();
      await (step > 0 ? this.wait(Math.min(step, 10)) : Bun.sleep(30));
    }
    return true;
  }

  private modelPid(): number { const file = join(this.root, "box/run/model.pid"); return existsSync(file) ? Number(readFileSync(file, "utf8")) : 0; }
  private fxPid(): number {
    const pane = Number(this.tmux("list-panes", "-t", "fx", "-F", "#{pane_pid}"));
    return pane ? Number(Bun.spawnSync(["/usr/bin/pgrep", "-P", String(pane)], { timeout: 10_000 }).stdout.toString().trim().split("\n")[0]) : 0;
  }
  private tmux(...args: string[]) { return Bun.spawnSync([join(this.root, "bin/tmux"), ...args]).stdout.toString().trim(); }

  /// `workMs` is 4 ns for each instruction, as in the Linux box. There are no
  /// `pages`: an fx that gives memory back to macOS uses more new pages, so
  /// more of them is not worse here.
  async usage(): Promise<Usage> {
    const now = usage(this.fxPid());
    if (!now) throw new Error("fx does not run, so it has no cost");
    return { peakMb: Number(now.peakBytes) / 1048576, workMs: Number(now.instructions) * 4e-6 };
  }

  private async detach() { if (this.attached) await this.must("hdiutil", "detach", "-quiet", "-force", join(this.root, "data")); this.attached = false; }
  unplugDisk() { return this.detach(); }

  /// The power goes: only what macOS wrote to the disk image stays.
  async cutPower() {
    if (this.attached) { const kept = `${this.image}.kept`; copyFileSync(this.image, kept); this.image = kept; }
    this.stopPrograms();
    await this.detach();
  }

  async powerOn() {
    await this.must("hdiutil", "attach", "-quiet", "-nobrowse", "-noverify", "-owners", "on", "-mountpoint", join(this.root, "data"), this.image);
    this.attached = true;
  }

  private stopPrograms() {
    const fx = this.fxPid(), model = this.modelPid();
    if (fx) process.kill(fx, "SIGKILL");
    this.tmux("kill-session", "-t", "fx"); // its server ends with its last session
    if (model && usage(model)) process.kill(model, "SIGKILL");
    rmSync(join(this.root, "box/run/model.pid"), { force: true });
    this.clock.forgetWaits();
  }

  /// Also runs when this program ends in the middle of a story.
  stopNow() {
    live.delete(this);
    this.stopPrograms();
    if (this.attached) Bun.spawnSync(["hdiutil", "detach", "-quiet", "-force", join(this.root, "data")]);
    this.attached = false;
    rmSync(this.root, { recursive: true, force: true });
  }
  async stop() { this.stopNow(); }
}
