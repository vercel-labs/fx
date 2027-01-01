// Walks the built fx along tests/tla/intercom/IntercomSwitch.tla, the
// experimental.intercom switch, spec to code: TLC dumps the state
// graph of a walk-*.cfg, and each step the model allows is done on the real
// fx, in a profile and workspace of its own:
//
//   Set(word), Unset   ./zig-out/bin/fx config set|unset experimental.intercom
//   EditProfile(v)     settings.json rewritten by hand: a boolean, "true" as a
//                      string, a cut-off file, or a folder in its place
//   EditEntry(v)       the workspace's `workspaces` entry in settings.json
//   EditProject(v)     the workspace's .fx.json
//   Launch(p), Quit(p) an interactive fx in tmux, and /quit
//
// After each step it reads the files back, each command's exit code, and,
// for each running fx, the value that process traced when it started
// (`experimental.intercom=... at launch`, FX_TRACE_SCOPES=config), and the
// walk fails unless the model reaches the same state. A process that traces
// the switch a second time, as a live re-read would, is a failure too.
//
//   bun tests/tla/drivers/intercom/switch.ts [--walks N] [--steps N] [--seed S] [--verbose]
//   bun tests/tla/drivers/intercom/switch.ts --self-check
//
// The code is design b, so the walk follows walk-b.cfg. --self-check also
// walks fx along walk-a.cfg (design a, which the code is not) and along
// walk-mutant-*.cfg, each a model with one planted bug, and
// fails unless each of those walks fails: the driver can tell the code from
// a model it does not follow.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { loadGraph } from "../graph.mjs";
import { binary, targetHelpers, targetModule, testEnvironment } from "../lib/context";
import { TLA_ROOT, outDir, runTlc } from "../lib/tlc";

const SPEC_DIR = join(TLA_ROOT, "intercom");
const KEY = "experimental.intercom";
const START_TIMEOUT_MS = 20_000;

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  return at >= 0 ? Number(process.argv[at + 1]) : fallback;
}
const walks = option("--walks", 60);
const stepsPerWalk = option("--steps", 40);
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

type Act = { name: string; word?: string; value?: string; proc?: number };
type Model = { profile: string; entry: string; project: string; kept: boolean; procs: Record<string, string> | string[]; result: string; launched: string; act: Act };

const { TmuxSession } = await targetHelpers();
const { waitForCondition } = await targetModule("fixtures/shared-helpers.ts");

async function graphOf(cfg: string) {
  const dir = outDir(`intercom-switch-${cfg}`);
  const run = await runTlc(dir, "IntercomSwitch.tla", `${cfg}.cfg`, ["IntercomSwitch.tla", `${cfg}.cfg`], SPEC_DIR, ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) throw new Error(`TLC failed on ${cfg}.cfg: see ${dir}/tlc.log`);
  return { graph: await loadGraph(join(dir, "graph.dot")), states: run.distinctStates };
}

// procs prints as a sequence <<"down">>, which parses as an array.
function procList(procs: Model["procs"]): string[] {
  return Array.isArray(procs) ? procs : Object.values(procs);
}

function view(state: Model): string {
  return JSON.stringify({
    profile: state.profile,
    entry: state.entry,
    project: state.project,
    kept: state.kept,
    procs: procList(state.procs),
    result: state.result,
    launched: state.launched,
  });
}

/// One profile and workspace, and the fx processes started in them.
class Code {
  readonly root = mkdtempSync("/tmp/fx-tla-intercom-");
  readonly home = join(this.root, "home");
  readonly workspace = join(this.root, "workspace");
  readonly settings = join(this.home, ".fx", "settings.json");
  readonly problems: string[] = [];
  private result = "none";
  private launched = "none";
  private readonly sessions = new Map<number, { session: InstanceType<typeof TmuxSession>; trace: string; value: string }>();
  private starts = 0;

  constructor(private readonly nprocs: number) {
    mkdirSync(join(this.home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(this.workspace);
    this.writeProfile("absent", "absent");
  }

  private env(extra: Record<string, string> = {}) {
    return testEnvironment({ HOME: this.home, AI_GATEWAY_API_KEY: "intercom-switch-driver", ...extra });
  }

  private config(args: string[]): number {
    const run = Bun.spawnSync([binary, "config", ...args], { cwd: this.workspace, env: this.env(), stdout: "pipe", stderr: "pipe" });
    if (verbose) console.log(`  fx config ${args.join(" ")} -> ${run.exitCode} ${run.stdout.toString().trim()} ${run.stderr.toString().trim()}`);
    return run.exitCode ?? -1;
  }

  /// The profile as fx would read it, and its workspace entry.
  private readProfile(): { profile: string; entry: string; kept: boolean; json: Record<string, unknown> | null } {
    if (statSync(this.settings).isDirectory()) return { profile: "unreadable", entry: "absent", kept: true, json: null };
    let json: Record<string, unknown>;
    try {
      json = JSON.parse(readFileSync(this.settings, "utf8"));
    } catch {
      return { profile: "malformed", entry: "absent", kept: true, json: null };
    }
    const token = (value: unknown) => (value === undefined ? "absent" : typeof value === "boolean" ? String(value) : "wrongType");
    const top = (json.experimental as Record<string, unknown> | undefined)?.intercom;
    const folder = (json.workspaces as Record<string, { experimental?: Record<string, unknown> }> | undefined)?.[this.workspace];
    const entry = folder?.experimental?.intercom;
    if (entry !== undefined && typeof entry !== "boolean") this.problems.push(`the workspace entry holds ${JSON.stringify(entry)}`);
    return { profile: token(top), entry: token(entry), kept: json.theme === "light", json };
  }

  private writeProfile(profile: string, entry: string) {
    rmSync(this.settings, { recursive: true, force: true });
    if (profile === "unreadable") return mkdirSync(this.settings);
    if (profile === "malformed") return writeFileSync(this.settings, '{"theme":"light","experimental":{"intercom":true}', { mode: 0o600 });
    const json: Record<string, unknown> = { theme: "light" };
    if (profile !== "absent") json.experimental = { intercom: profile === "wrongType" ? "true" : profile === "true" };
    if (entry !== "absent") json.workspaces = { [this.workspace]: { experimental: { intercom: entry === "true" } } };
    writeFileSync(this.settings, `${JSON.stringify(json)}\n`, { mode: 0o600 });
  }

  async perform(act: Act) {
    switch (act.name) {
      case "Set":
        this.result = this.config(["set", KEY, act.word!]) === 0 ? "saved" : "refused";
        return;
      case "Unset":
        this.result = this.config(["unset", KEY]) === 0 ? "saved" : "refused";
        return;
      case "EditProfile": {
        const now = this.readProfile();
        const broken = (value: string) => value === "malformed" || value === "unreadable";
        this.writeProfile(act.value!, broken(now.profile) || broken(act.value!) ? "absent" : now.entry);
        this.result = "none";
        return;
      }
      case "EditEntry": {
        const now = this.readProfile();
        if (!now.json) throw new Error("an entry edit on a file fx can't read");
        const workspaces = (now.json.workspaces ?? {}) as Record<string, unknown>;
        if (act.value === "absent") delete workspaces[this.workspace];
        else workspaces[this.workspace] = { experimental: { intercom: act.value === "true" } };
        now.json.workspaces = workspaces;
        writeFileSync(this.settings, `${JSON.stringify(now.json)}\n`, { mode: 0o600 });
        this.result = "none";
        return;
      }
      case "EditProject": {
        const path = join(this.workspace, ".fx.json");
        if (act.value === "absent") rmSync(path, { force: true });
        else writeFileSync(path, `${JSON.stringify({ experimental: { intercom: act.value === "true" } })}\n`);
        this.result = "none";
        return;
      }
      case "Launch":
        await this.launch(act.proc!);
        this.result = "none";
        return;
      case "Quit":
        await this.quit(act.proc!);
        this.result = "none";
        return;
      default:
        throw new Error(`no step for ${act.name}`);
    }
  }

  private async launch(proc: number) {
    this.starts += 1;
    const trace = join(this.root, `trace-${this.starts}.log`);
    const stderr = join(this.root, `stderr-${this.starts}.log`);
    const session = await TmuxSession.create({
      stderrPath: stderr,
      cmd: binary,
      cwd: this.workspace,
      env: this.env({ FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "config" }),
      remainOnExit: true,
      startupWaitMs: 0,
    });
    // fx traces the switch once it read it, or ends at once when it refuses.
    await waitForCondition(() => launchValues(trace).length > 0 || session.paneStatus().dead, START_TIMEOUT_MS);
    const values = launchValues(trace);
    if (values.length > 0) {
      this.sessions.set(proc, { session, trace, value: values[0]! });
      this.launched = values[0]!;
      return;
    }
    if (!session.paneStatus().dead) {
      this.problems.push(`fx neither started nor refused within ${START_TIMEOUT_MS} ms: ${(await session.capturePane()).trim()}`);
      await session.kill();
      return;
    }
    await session.kill();
    const said = existsSync(stderr) ? readFileSync(stderr, "utf8") : "";
    if (!said.startsWith("fx: ~/.fx/settings.json is ignored: ") || !said.endsWith("\n")) this.problems.push(`fx ended at start without the refusal: ${JSON.stringify(said)}`);
    this.launched = "refused";
  }

  private async quit(proc: number) {
    const running = this.sessions.get(proc);
    if (!running) throw new Error(`process ${proc} is not running`);
    this.sessions.delete(proc);
    await running.session.sendText("/quit");
    if (!(await waitForCondition(() => running.session.paneStatus().dead, START_TIMEOUT_MS))) this.problems.push(`process ${proc} did not end after /quit`);
    await running.session.kill();
  }

  async settle(): Promise<unknown> {
    const { profile, entry, kept } = this.readProfile();
    const projectPath = join(this.workspace, ".fx.json");
    const project = existsSync(projectPath) ? String(JSON.parse(readFileSync(projectPath, "utf8")).experimental.intercom) : "absent";
    const procs: string[] = [];
    for (let proc = 1; proc <= this.nprocs; proc += 1) {
      const running = this.sessions.get(proc);
      if (!running || running.session.paneStatus().dead) {
        if (running) this.problems.push(`process ${proc} ended on its own`);
        procs.push("down");
        continue;
      }
      const values = launchValues(running.trace);
      if (values.length !== 1) this.problems.push(`process ${proc} traced the switch ${values.length} times: ${values.join(", ")}`);
      procs.push(running.value);
    }
    return JSON.parse(JSON.stringify({ profile, entry, project, kept, procs, result: this.result, launched: this.launched }));
  }

  async close() {
    for (const { session } of this.sessions.values()) await session.kill().catch(() => {});
    this.sessions.clear();
    rmSync(this.root, { recursive: true, force: true });
  }
}

/// The values a process traced when it read the switch, in order.
function launchValues(trace: string): string[] {
  if (!existsSync(trace)) return [];
  return [...readFileSync(trace, "utf8").matchAll(/experimental\.intercom=(true|false) at launch/g)].map((match) => (match[1] === "true" ? "on" : "off"));
}

type Graph = Awaited<ReturnType<typeof loadGraph>>;

/// Walks the code along `graph`: `count` walks of at most `stepsPerWalk`
/// steps, each in a new profile. Each step is one the model allows from
/// where the walk stands, chosen at random among those that cross an edge no
/// walk has crossed yet, if any. After it the code must show a state the model
/// reaches by that step; a walk that shows another, or whose code reports a
/// problem, prints its path and ends the run as failed.
async function walkCode(graph: Graph, count: number) {
  const random = rng(seed);
  const actOf = (id: string) => (graph.states.get(id) as Model).act;
  const successors = (id: string) => [...(graph.next.get(id) ?? [])] as string[];
  const nprocs = procList((graph.states.get(graph.init) as Model).procs).length;
  const covered = new Set<string>();
  const totalEdges = [...graph.next.values()].reduce((sum, targets) => sum + targets.size, 0);
  let steps = 0;
  const tally: Record<string, number> = {};
  for (let walk = 1; walk <= count; walk += 1) {
    const code = new Code(nprocs);
    const path: string[] = [];
    let current = new Set<string>([graph.init]);
    try {
      for (let step = 0; step < stepsPerWalk; step += 1) {
        const options: { act: Act; fresh: boolean }[] = [];
        for (const from of current) {
          for (const to of successors(from)) {
            const act = actOf(to);
            let item = options.find((entry) => JSON.stringify(entry.act) === JSON.stringify(act));
            if (!item) options.push((item = { act, fresh: false }));
            if (!covered.has(`${from}>${to}`)) item.fresh = true;
          }
        }
        const fresh = options.filter((item) => item.fresh);
        const pool = fresh.length > 0 ? fresh : options;
        const { act } = pool[Math.floor(random() * pool.length)]!;
        path.push([act.name, act.word ?? act.value ?? act.proc ?? ""].join(" ").trim());
        await code.perform(act);
        const shown = JSON.stringify(await code.settle());
        if (code.problems.length > 0) throw new Error([...new Set(code.problems)].join("; "));
        if (verbose) console.log(`walk ${walk}: ${path.at(-1)} -> ${shown}`);
        steps += 1;
        tally[act.name] = (tally[act.name] ?? 0) + 1;
        const next = new Set<string>();
        const allowed = new Set<string>();
        for (const from of current) {
          for (const to of successors(from)) {
            if (JSON.stringify(actOf(to)) !== JSON.stringify(act)) continue;
            const seen = view(graph.states.get(to) as Model);
            allowed.add(seen);
            if (seen !== shown) continue;
            next.add(to);
            covered.add(`${from}>${to}`);
          }
        }
        if (next.size === 0) {
          throw new Error(`the code shows ${shown}, and the model allows ${[...allowed].join(" or ")}`);
        }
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

let quietFailure = false;

async function walk(cfg: string, count: number) {
  const { graph, states } = await graphOf(cfg);
  return { ...(await walkCode(graph, count)), states };
}

const main = await walk("walk-b", walks);
console.log(`walk-b: ${main.failed ? "FAIL" : "ok"}, ${main.states} model states, ${main.steps} steps on the real fx, ${main.covered} of ${main.totalEdges} edges; steps: ${JSON.stringify(main.tally)}`);
let ok = !main.failed;

if (selfCheck && ok) {
  quietFailure = !verbose;
  for (const cfg of ["walk-a", "walk-mutant-workspace-entry", "walk-mutant-default-on", "walk-mutant-refused-write", "walk-mutant-live-read"]) {
    const run = await walk(cfg, walks * 3);
    console.log(`${cfg}: ${run.failed ? "ok, the code does not follow it" : "FAIL, the code followed a model it should break"} (${run.steps} steps)`);
    if (!run.failed) ok = false;
  }
}
process.exitCode = ok ? 0 : 1;
