// Walks the built fx and the real scan along
// tests/tla/intercom/IntercomDiscovery.tla, Intercom discovery (FXC-4547),
// spec to code: TLC dumps the state graph of a discovery-walk-*.cfg, and each
// step the model allows is done for real, in one profile with Intercom on:
//
//   Launch(p), LaunchResume(p, s)   an interactive fx in tmux, fresh or with
//                                   --resume; process 3 is an fx launched
//                                   with Intercom off
//                                   (ThirdKind "off") or a lab process that
//                                   offers a chat as another computer would
//                                   (ThirdKind "foreign")
//   Rename(p), Turn(p)              /rename, and a prompt the fake model
//                                   answers, which saves the chat
//   New(p), Resume(p, s)            /new, and /resume of a saved chat, found
//                                   in the picker by its title
//   Quit(p), Crash(p)               /quit, and kill -9
//   Scan(1, bad)                    one scan of the contacts folder by
//                                   lab_discovery.zig, which runs
//                                   src/core/intercom/ as process 1's reader;
//                                   each chat in `bad` has a folder where its
//                                   lock file belongs while the scan runs
//
// Every process runs in the profile's one folder, so a resume never moves a
// chat to another folder, which restarts fx there (D112); the E2E tests in
// tests/e2e/tui-intercom.test.ts cover chats in several folders. Every title
// is unique, a numbered /rename or the first prompt's, so the picker finds a
// saved chat by it.
//
// The model's Paint and Sync are the fx's own first frame and main loop
// passes, which the driver does not drive: after each step it waits until
// the code settles in a state the model reaches by that step and any number
// of Paint and Sync steps. It compares which processes run, the chat each
// has open, which chats are saved, every record in the folder (its chat, the
// process launch that wrote it, and its title), what the reader knows of
// each chat and where it found it, and what each scan listed.
//
//   bun tests/tla/drivers/intercom/discovery.ts [--walks N] [--steps N] [--seed S] [--verbose]
//   bun tests/tla/drivers/intercom/discovery.ts --self-check
//
// The code is design b: the walk follows discovery-walk-b (two fx processes
// and records a scan cannot read), discovery-walk-b-off, and
// discovery-walk-b-foreign. --self-check also walks the code along
// discovery-walk-current and the discovery-walk-mutant-* configs, each a
// model with one planted bug, and fails unless each of those walks fails.
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmdirSync } from "node:fs";
import { hostname } from "node:os";
import { join } from "node:path";
import { loadGraph } from "../graph.mjs";
import { targetModule } from "../lib/context";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

const SPEC_DIR = join(TLA_ROOT, "intercom");
const SETTLE_TIMEOUT_MS = 15_000;
const SETTLE_POLL_MS = 100;

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  return at >= 0 ? Number(process.argv[at + 1]) : fallback;
}
const walks = option("--walks", 8);
const stepsPerWalk = option("--steps", 24);
const seed = option("--seed", 1);
const verbose = process.argv.includes("--verbose");
const selfCheck = process.argv.includes("--self-check");

// mulberry32: small, seedable, and the same in every runtime.
function rng(start: number): () => number {
  let a = start >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

type Rec = { owner: number; epoch: number; id: number; title: string };
type Where = { proc: number; epoch: number };
type Act = { name: string; proc?: number; bad?: number[]; entries?: Rec[] };
type Model = {
  up: string[];
  epoch: number[];
  cur: number[];
  title: string[];
  saved: boolean[];
  used: number[];
  files: Rec[];
  known: string[][];
  from: Where[][];
  act: Act;
};

const INTERNAL = new Set(["Paint", "Sync"]);

const { Profile } = await targetModule("shell-sessions.ts");
const { waitForCondition } = await targetModule("fixtures/shared-helpers.ts");
type Shell = Awaited<ReturnType<InstanceType<typeof Profile>["launch"]>>;

/// What the driver compares: the model's state, or the code's, as one string.
type View = {
  up: string[];
  cur: number[];
  saved: number[];
  files: Record<number, { owner: number; epoch: number; title: string }>;
  known: Record<number, { status: string; at: Where }>;
};

function modelView(state: Model): string {
  const files: View["files"] = {};
  state.files.forEach((rec, index) => {
    if (rec.owner !== 0) files[index + 1] = { owner: rec.owner, epoch: rec.epoch, title: rec.title };
  });
  const known: View["known"] = {};
  (state.known[0] ?? []).forEach((status, index) => {
    const at = state.from[0]![index]!;
    if (status !== "never") known[index + 1] = { status, at: { proc: at.proc, epoch: at.epoch } };
  });
  return JSON.stringify({
    up: state.up.map((up) => (up === "down" ? "down" : "up")),
    cur: state.cur,
    saved: state.saved.flatMap((saved, index) => (saved ? [index + 1] : [])),
    files,
    known,
  } satisfies View);
}

/// The model's title for a record's: "t1" stands for any title a chat has,
/// whether a /rename or its first prompt gave it.
function titleOf(title: string): string {
  return title === "" ? "none" : "t1";
}

function recKey(recs: Rec[]): string {
  return JSON.stringify([...recs].map((rec) => [rec.owner, rec.epoch, rec.id, rec.title]).sort());
}

/// One lab process: a scanner, or a process of another computer.
class Lab {
  private readonly proc;
  private readonly lines: string[] = [];
  private buffer = "";
  private waiting: ((line: string) => void) | null = null;

  constructor(path: string) {
    this.proc = Bun.spawn([path], { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
    void this.read();
  }

  get pid(): number {
    return this.proc.pid;
  }

  get exited(): boolean {
    return this.proc.exitCode !== null || this.proc.signalCode !== null;
  }

  private async read() {
    const decoder = new TextDecoder();
    for await (const chunk of this.proc.stdout) {
      this.buffer += decoder.decode(chunk);
      let at: number;
      while ((at = this.buffer.indexOf("\n")) >= 0) {
        const line = this.buffer.slice(0, at);
        this.buffer = this.buffer.slice(at + 1);
        if (this.waiting) {
          const deliver = this.waiting;
          this.waiting = null;
          deliver(line);
        } else this.lines.push(line);
      }
    }
  }

  async ask(op: object): Promise<any> {
    this.proc.stdin.write(`${JSON.stringify(op)}\n`);
    this.proc.stdin.flush();
    const line = this.lines.shift() ?? (await new Promise<string>((resolve) => (this.waiting = resolve)));
    const reply = JSON.parse(line);
    if (reply.error) throw new Error(`lab ${JSON.stringify(op)}: ${reply.error}`);
    return reply;
  }

  async end() {
    this.proc.stdin.end();
    await this.proc.exited;
  }

  async crash() {
    this.proc.kill("SIGKILL");
    await this.proc.exited;
  }
}

async function buildLab(): Promise<string> {
  const dir = outDir("intercom-discovery-lab");
  const path = join(dir, "lab_discovery");
  const build = Bun.spawnSync([
    "zig", "build-exe", "-O", "ReleaseSafe", "--dep", "intercom",
    `-Mroot=${join(TLA_ROOT, "drivers", "intercom", "lab_discovery.zig")}`,
    `-Mintercom=${join(REPO_ROOT, "src", "core", "intercom", "intercom.zig")}`,
    `-femit-bin=${path}`,
  ], { cwd: dir, stdout: "pipe", stderr: "pipe" });
  if (build.exitCode !== 0) throw new Error(`the lab did not build: ${build.stderr.toString()}`);
  return path;
}

/// A running process: an fx, or a lab that offers chat `id` as another computer.
type Proc = { kind: string; shell?: Shell; lab?: Lab; id?: string };

/// One profile, its fx processes, and process 1's reader.
class Code {
  readonly profile = new Profile("intercom-discovery");
  readonly dir = join(this.profile.home, ".fx", "intercom");
  readonly problems: string[] = [];
  private readonly procs = new Map<number, Proc>();
  private readonly realIds = new Map<number, string>();
  private readonly launches = new Map<number, Where>();
  private readonly epochs = new Map<number, number>();
  private readonly reader: Lab;
  private known: { id: string; status: string; pid: number }[] = [];
  private readonly titles = new Map<string, string>();
  private turns = 0;
  private renames = 0;
  private foreign = 0;
  lastScan: Rec[] = [];

  constructor(private readonly labPath: string, private readonly kinds: string[]) {
    this.profile.settings({ experimental: { intercom: true } });
    this.reader = new Lab(labPath);
  }

  private modelId(real: string): number {
    for (const [model, id] of this.realIds) if (id === real) return model;
    this.problems.push(`a chat the walk never opened: ${real}`);
    return -1;
  }

  private shell(proc: number): Shell {
    const shell = this.procs.get(proc)?.shell;
    if (!shell) throw new Error(`process ${proc} runs no fx`);
    return shell;
  }

  private noteLaunch(proc: number, pid: number) {
    const epoch = (this.epochs.get(proc) ?? 0) + 1;
    this.epochs.set(proc, epoch);
    this.launches.set(pid, { proc, epoch });
  }

  private async launchFx(proc: number, args: string[]) {
    const kind = this.kinds[proc - 1]!;
    if (kind === "off") this.profile.settings({ experimental: { intercom: false } });
    const shell: Shell = await this.profile.launch({ args });
    if (kind === "off") this.profile.settings({ experimental: { intercom: true } });
    this.procs.set(proc, { kind, shell });
    this.noteLaunch(proc, shell.pid);
    if (proc === 1) await this.reader.ask({ op: "forget" });
  }

  /// Does `act`, which leads to the model states `targets`.
  async perform(act: Act, targets: Model[]) {
    const proc = act.proc!;
    const opened = targets[0]!.cur[proc - 1]!;
    switch (act.name) {
      case "Launch":
        if (this.kinds[proc - 1] === "foreign") return this.launchForeign(proc, opened);
        await this.launchFx(proc, []);
        this.realIds.set(opened, this.shell(proc).current()!);
        return;
      case "LaunchResume":
        return this.launchFx(proc, ["--resume", this.realIds.get(opened)!]);
      case "Rename": {
        this.renames += 1;
        const title = `renamed-${this.renames}`;
        await this.shell(proc).command(`/rename ${title}`);
        this.titles.set(this.shell(proc).current()!, title);
        return;
      }
      case "Turn": {
        this.turns += 1;
        const prompt = `Discovery turn ${this.turns}.`;
        await this.shell(proc).prompt(prompt, `ANSWER_${this.turns}`);
        // The first turn names an untitled chat after its prompt.
        const id = this.shell(proc).current()!;
        if (!this.titles.has(id)) this.titles.set(id, prompt);
        return;
      }
      case "New":
        this.realIds.set(opened, await this.shell(proc).newSession("/new"));
        return;
      case "Resume":
        return this.resume(proc, this.realIds.get(opened)!);
      case "Quit": {
        const running = this.procs.get(proc)!;
        this.procs.delete(proc);
        if (running.lab) {
          await running.lab.ask({ op: "withdraw", dir: this.dir });
          return running.lab.end();
        }
        await running.shell!.quit();
        return;
      }
      case "Crash": {
        const running = this.procs.get(proc)!;
        this.procs.delete(proc);
        if (running.lab) return running.lab.crash();
        return running.shell!.crash();
      }
      case "Scan":
        return this.scan(act.bad ?? [], targets[0]!.cur[0]!);
      default:
        throw new Error(`no step for ${act.name}`);
    }
  }

  private async launchForeign(proc: number, opened: number) {
    this.foreign += 1;
    const id = `foreign${this.foreign}`;
    const lab = new Lab(this.labPath);
    mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    await lab.ask({
      op: "offer",
      dir: this.dir,
      contact: { id, title: "", folder: "/Users/example/elsewhere", mode: "ask", state: "idle", activity_ms: Date.now(), pid: lab.pid, started_ms: Date.now(), host: "another-computer" },
    });
    this.procs.set(proc, { kind: "foreign", lab, id });
    this.noteLaunch(proc, lab.pid);
    this.realIds.set(opened, id);
  }

  private async resume(proc: number, id: string) {
    const shell = this.shell(proc);
    await shell.session.sendKeys("C-u");
    await shell.session.sendText("/resume");
    await shell.session.waitForPane((pane: string) => pane.includes("Sessions"), SETTLE_TIMEOUT_MS);
    await shell.session.sendLiteralText(this.titles.get(id)!);
    await shell.session.waitForPane((pane: string) => pane.includes("Sessions 1"), SETTLE_TIMEOUT_MS);
    await shell.session.sendKeys("Enter");
    if (!(await waitForCondition(() => shell.current() === id, SETTLE_TIMEOUT_MS))) this.problems.push(`/resume did not open ${id}`);
    await shell.session.waitForStableComposer(SETTLE_TIMEOUT_MS);
  }

  private async scan(bad: number[], own: number) {
    const moved: string[] = [];
    try {
      for (const model of bad) {
        const lock = join(this.dir, `${this.realIds.get(model)}.lock`);
        renameSync(lock, `${lock}.aside`);
        mkdirSync(lock);
        moved.push(lock);
      }
      const reply = await this.reader.ask({ op: "scan", dir: this.dir, host: hostname(), self: this.realIds.get(own) ?? null });
      this.known = reply.known;
      this.lastScan = reply.found.map((found: { id: string; title: string; pid: number }) => ({
        owner: this.launches.get(found.pid)?.proc ?? -1,
        epoch: this.launches.get(found.pid)?.epoch ?? -1,
        id: this.modelId(found.id),
        title: titleOf(found.title),
      }));
    } finally {
      for (const lock of moved) {
        rmdirSync(lock);
        renameSync(`${lock}.aside`, lock);
      }
    }
  }

  observe(): string {
    const up: string[] = [];
    const cur: number[] = [];
    for (let proc = 1; proc <= this.kinds.length; proc += 1) {
      const running = this.procs.get(proc);
      const alive = running && (running.lab ? !running.lab.exited : !running.shell!.session.paneStatus().dead);
      if (running && !alive) this.problems.push(`process ${proc} ended on its own`);
      up.push(alive ? "up" : "down");
      if (!alive) cur.push(0);
      else if (running!.lab) cur.push(this.modelId(running!.id!));
      else cur.push(this.modelId(running!.shell!.current()!));
    }
    const saved = Object.keys(this.profile.disk()).map((id) => this.modelId(id)).sort((a, b) => a - b);
    const files: View["files"] = {};
    if (existsSync(this.dir)) {
      for (const name of readdirSync(this.dir)) {
        if (!name.endsWith(".json")) continue;
        const record = JSON.parse(readFileSync(join(this.dir, name), "utf8"));
        const at = this.launches.get(record.pid);
        if (!at) this.problems.push(`a record of no launch of the walk: ${name}`);
        files[this.modelId(name.slice(0, -".json".length))] = { owner: at?.proc ?? -1, epoch: at?.epoch ?? -1, title: titleOf(record.title) };
      }
    }
    const known: View["known"] = {};
    for (const peer of this.known) {
      const status = peer.status === "withdrawn" || peer.status === "ended" ? "closed" : peer.status;
      known[this.modelId(peer.id)] = { status, at: this.launches.get(peer.pid) ?? { proc: -1, epoch: -1 } };
    }
    return JSON.stringify({ up, cur, saved, files, known } satisfies View);
  }

  async close() {
    for (const running of this.procs.values()) {
      if (running.lab) await running.lab.crash().catch(() => {});
    }
    await this.reader.end().catch(() => {});
    await this.profile.close(false);
  }
}

type Graph = Awaited<ReturnType<typeof loadGraph>>;

async function graphOf(cfg: string) {
  const dir = outDir(`intercom-discovery-${cfg}`);
  const run = await runTlc(dir, "IntercomDiscovery.tla", `${cfg}.cfg`, ["IntercomDiscovery.tla", `${cfg}.cfg`], SPEC_DIR, ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) throw new Error(`TLC failed on ${cfg}.cfg: see ${dir}/tlc.log`);
  const graph = await loadGraph(join(dir, "graph.dot"));
  return { graph, states: graph.states.size };
}

/// The key a step is chosen by: its action, process, the chat it opens, and
/// the records a scan cannot read. What a scan finds is its result, not a choice.
function choiceOf(graph: Graph, to: string): string {
  const state = graph.states.get(to) as Model;
  const act = state.act;
  const opens = ["Launch", "LaunchResume", "New", "Resume"].includes(act.name) ? state.cur[act.proc! - 1] : undefined;
  return JSON.stringify({ name: act.name, proc: act.proc, opens, bad: act.bad ? [...act.bad].sort() : undefined });
}

/// `ids`, with every state they reach by Paint and Sync steps.
function closure(graph: Graph, ids: Set<string>): Set<string> {
  const result = new Set(ids);
  const queue = [...ids];
  while (queue.length > 0) {
    const from = queue.pop()!;
    for (const to of graph.next.get(from) ?? []) {
      if (result.has(to) || !INTERNAL.has((graph.states.get(to) as Model).act.name)) continue;
      result.add(to);
      queue.push(to);
    }
  }
  return result;
}

/// Whether state `id` has no Paint or Sync step left.
function isSettled(graph: Graph, id: string): boolean {
  for (const to of graph.next.get(id) ?? []) if (INTERNAL.has((graph.states.get(to) as Model).act.name)) return false;
  return true;
}

let quietFailure = false;

/// Walks the code along `graph`: `count` walks of at most `stepsPerWalk`
/// steps, each in a new profile. Each step is one the model allows from
/// where the walk stands, chosen at random among those that cross an edge no
/// walk has crossed yet, if any.
async function walkCode(graph: Graph, count: number, labPath: string, kinds: string[], start: string[] = []) {
  const random = rng(seed);
  const covered = new Set<string>();
  const observable = (from: string) => [...(graph.next.get(from) ?? [])].filter((to) => !INTERNAL.has((graph.states.get(to) as Model).act.name));
  const totalEdges = [...graph.next.entries()].reduce((sum, [from]) => sum + observable(from).length, 0);
  let steps = 0;
  const tally: Record<string, number> = {};
  for (let walk = 1; walk <= count; walk += 1) {
    const code = new Code(labPath, kinds);
    const path: string[] = [];
    let current = new Set([...closure(graph, new Set([graph.init]))].filter((id) => isSettled(graph, id)));
    try {
      for (let step = 0; step < stepsPerWalk; step += 1) {
        const options = new Map<string, { fresh: boolean; targets: string[] }>();
        for (const from of current) {
          for (const to of observable(from)) {
            const key = choiceOf(graph, to);
            const item = options.get(key) ?? { fresh: false, targets: [] };
            item.targets.push(to);
            if (!covered.has(`${from}>${to}`)) item.fresh = true;
            options.set(key, item);
          }
        }
        if (options.size === 0) break;
        const fresh = [...options].filter(([, item]) => item.fresh);
        const scripted = walk === 1 && step < start.length ? [...options].filter(([option]) => option === start[step]) : [];
        const pool = scripted.length > 0 ? scripted : fresh.length > 0 ? fresh : [...options];
        const [key, chosen] = pool[Math.floor(random() * pool.length)]!;
        const act = (graph.states.get(chosen.targets[0]!) as Model).act;
        path.push(key);
        await code.perform(act, chosen.targets.map((to) => graph.states.get(to) as Model));
        steps += 1;
        tally[act.name] = (tally[act.name] ?? 0) + 1;

        // The states the step reaches, with what a scan found.
        const reached = new Set<string>();
        for (const from of current) {
          for (const to of observable(from)) {
            if (choiceOf(graph, to) !== key) continue;
            if (act.name === "Scan" && recKey((graph.states.get(to) as Model).act.entries ?? []) !== recKey(code.lastScan)) continue;
            reached.add(to);
          }
        }
        // The fx paints and syncs at once, so once it settled it shows a state
        // with no Paint or Sync left (`Quiet`): a record the model writes and
        // the code does not cannot hide behind a pass not run yet.
        const allowed = [...closure(graph, reached)].filter((id) => isSettled(graph, id));
        const views = new Map<string, string[]>();
        for (const id of allowed) {
          const seen = modelView(graph.states.get(id) as Model);
          views.set(seen, [...(views.get(seen) ?? []), id]);
        }
        // Wait until the code shows the same view twice in a row, and it is
        // one the model allows.
        let shown = code.observe();
        let previous = "";
        const settled = await waitForCondition(() => {
          previous = shown;
          shown = code.observe();
          return shown === previous && views.has(shown);
        }, SETTLE_TIMEOUT_MS, SETTLE_POLL_MS);
        if (code.problems.length > 0) throw new Error([...new Set(code.problems)].join("; "));
        if (!settled) {
          const scanNote = act.name === "Scan" ? ` (the scan found ${recKey(code.lastScan)}, the model allows ${[...new Set([...(graph.next.get([...current][0]!) ?? [])].map((to) => recKey((graph.states.get(to) as Model).act.entries ?? [])))].join(" or ")})` : "";
          throw new Error(`the code shows ${shown}, and the model allows ${[...views.keys()].join(" or ")}${scanNote}`);
        }
        if (verbose) console.log(`walk ${walk}: ${key} -> ${shown}`);
        const next = new Set(views.get(shown));
        for (const from of current) for (const to of observable(from)) if (reached.has(to)) covered.add(`${from}>${to}`);
        current = next;
      }
    } catch (error) {
      if (!quietFailure) console.error(`FAIL walk ${walk} after ${path.join(", ")}: ${(error as Error).message}`);
      await code.close();
      return { failed: true, steps, covered: covered.size, totalEdges, tally };
    }
    await code.close();
  }
  return { failed: false, steps, covered: covered.size, totalEdges, tally };
}

function kindsOf(cfg: string): string[] {
  const text = readFileSync(join(SPEC_DIR, `${cfg}.cfg`), "utf8");
  const nprocs = Number(/NProcs = (\d+)/.exec(text)![1]);
  const third = /ThirdKind = "(\w+)"/.exec(text)![1]!;
  return Array.from({ length: nprocs }, (_, index) => (index === 2 ? third : "on"));
}

async function walk(cfg: string, count: number, labPath: string, start: string[] = []) {
  const { graph, states } = await graphOf(cfg);
  return { ...(await walkCode(graph, count, labPath, kindsOf(cfg), start)), states };
}

/// The first steps of the first walk along a model whose case only a few
/// paths show. b-foreign: a process of another computer offers a chat and
/// ends without removing it, and process 1 scans, which must keep the
/// record. loss-is-closure: process 2 offers a chat, process 1 finds it,
/// then cannot read its record. foreign-removed: a process of another
/// computer offers a chat, and process 1 scans while it holds its lock.
const startOf: Record<string, string[]> = {
  "discovery-walk-b-foreign": [
    { name: "Launch", proc: 3, opens: 1 },
    { name: "Launch", proc: 1, opens: 2 },
    { name: "Crash", proc: 3 },
    { name: "Scan", proc: 1, bad: [] },
  ].map((step) => JSON.stringify(step)),
  "discovery-walk-mutant-loss-is-closure": [
    { name: "Launch", proc: 2, opens: 1 },
    { name: "Launch", proc: 1, opens: 2 },
    { name: "Scan", proc: 1, bad: [] },
    { name: "Scan", proc: 1, bad: [1] },
  ].map((step) => JSON.stringify(step)),
  "discovery-walk-mutant-foreign-removed": [
    { name: "Launch", proc: 3, opens: 1 },
    { name: "Launch", proc: 1, opens: 2 },
    { name: "Scan", proc: 1, bad: [] },
  ].map((step) => JSON.stringify(step)),
};

const labPath = await buildLab();
let ok = true;
for (const cfg of ["discovery-walk-b", "discovery-walk-b-off", "discovery-walk-b-foreign"]) {
  const run = await walk(cfg, walks, labPath, startOf[cfg]);
  console.log(`${cfg}: ${run.failed ? "FAIL" : "ok"}, ${run.states} model states, ${run.steps} steps on the real fx, ${run.covered} of ${run.totalEdges} edges; steps: ${JSON.stringify(run.tally)}`);
  if (run.failed) ok = false;
}

if (selfCheck && ok) {
  quietFailure = !verbose;
  for (const cfg of [
    "discovery-walk-current",
    "discovery-walk-mutant-no-cleanup",
    "discovery-walk-mutant-keep-old",
    "discovery-walk-mutant-loss-is-closure",
    "discovery-walk-mutant-off-publishes",
    "discovery-walk-mutant-foreign-listed",
    "discovery-walk-mutant-foreign-removed",
  ]) {
    const run = await walk(cfg, walks * 4, labPath, startOf[cfg]);
    console.log(`${cfg}: ${run.failed ? "ok, the code does not follow it" : "FAIL, the code followed a model it should break"} (${run.steps} steps)`);
    if (!run.failed) ok = false;
  }
}
process.exitCode = ok ? 0 : 1;
