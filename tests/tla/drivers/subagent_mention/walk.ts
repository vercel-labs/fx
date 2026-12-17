// Checks the real subagent mention resolution and note
// (src/core/agent_mentions/agent_mentions.zig) against every delivery its
// model, tests/tla/subagent_mention/SubagentMention.tla, can make.
//
// TLC writes the state graph of design B (design-b-chart.cfg: one prompt, one
// mention, closes and a replacement under the same name). For every step
// where a prompt enters model context, at turn start (StartTurn) or by
// joining a running turn (SteerJoin), the driver gives lab.zig the subagents
// open just before the step and the ids the prompt's picked mentions bound.
// The real code must give each mention the status the model delivered
// (StableIdentity, HonestStatus) and keep one note line for each bound
// agent (TextPreserved); a prompt that picks one agent twice names it once. Typed or pasted names carry no binding and
// reach no note.
//
// --self-check builds the lab from copies of the module with one planted
// bug each and requires the walk to reject every one.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/subagent_mention/walk.ts
//   bun tests/tla/drivers/subagent_mention/walk.ts --self-check
//
// Exit codes: 0 every delivery matched (and, with --self-check, every planted
// bug was rejected), 1 a mismatch or a missed planted bug, 2 a toolchain or
// build failure.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Ref = { chosen: string; resolved: string; status: string; liveNow: boolean };
type Delivery = { pid: number; refs: Ref[]; count: number; steer: boolean; inTurn: number };
type State = { alive: Set<string>; delivered: Delivery[] };
type Edge = { to: string; label: string };
type Case = { open: string[]; refs: string[]; statuses: string[]; at: string };

const ModuleDir = join(REPO_ROOT, "src", "core", "agent_mentions");
const ModelDir = join(TLA_ROOT, "subagent_mention");

// Planted bugs for --self-check: each replaces one piece of the real module.
const Mutations: Array<{ name: string; from: string; to: string }> = [
  {
    name: "same-agent-by-name",
    from: "return a.relation == b.relation and std.mem.eql(u8, a.child_id, b.child_id);",
    to: "return a.relation == b.relation and std.mem.eql(u8, a.name, b.name);",
  },
  {
    name: "note-drops-unavailable",
    from: "        const name = if (isAgentName(ref.name))",
    to: "        if (status == .unavailable) continue;\n        const name = if (isAgentName(ref.name))",
  },
];

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

function buildLab(out: string, name: string, mutation?: { from: string; to: string }): string {
  const dir = join(out, `${name}-module`);
  mkdirSync(dir, { recursive: true });
  let source = readFileSync(join(ModuleDir, "agent_mentions.zig"), "utf8");
  if (mutation) {
    if (!source.includes(mutation.from)) fail(2, `planted bug ${name} no longer matches the module`);
    source = source.replace(mutation.from, mutation.to);
  }
  writeFileSync(join(dir, "agent_mentions.zig"), source);
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "--dep", "agent_mentions",
      `-Mroot=${join(TLA_ROOT, "drivers", "subagent_mention", "lab.zig")}`, `-Magent_mentions=${join(dir, "agent_mentions.zig")}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

/// TLC prints the model values c1 and c2 bare and `alive` as a function;
/// this reads both into what parseValue takes.
function readState(label: string): State {
  const fields = new Map<string, string>();
  for (const entry of label.split(/\n(?=\/\\ )/)) {
    const match = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
    if (match) fields.set(match[1]!, match[2]!.trim());
  }
  const alive = new Set<string>();
  for (const pair of (fields.get("alive") ?? "").matchAll(/(c\d) :> (TRUE|FALSE)/g)) {
    if (pair[2] === "TRUE") alive.add(pair[1]!);
  }
  const quoted = (fields.get("delivered") ?? "{}").replace(/\bc(\d)\b/g, "\"c$1\"");
  return { alive, delivered: parseValue(quoted) as Delivery[] };
}

async function loadGraph(out: string) {
  const dir = join(out, "graph");
  const run = await runTlc(dir, "SubagentMention", "design-b-chart.cfg", ["SubagentMention.tla", "design-b-chart.cfg"], ModelDir,
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on SubagentMention.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const states = new Map<string, State>();
  const next = new Map<string, Edge[]>();
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for (const line of dot.split("\n")) {
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)/.exec(line);
    if (edge) {
      const [, from, to, label] = edge;
      if (!next.has(from!)) next.set(from!, []);
      next.get(from!)!.push({ to: to!, label: label! });
      continue;
    }
    const node = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"/.exec(line);
    if (node) states.set(node[1]!, readState(unescape(node[2]!)));
  }
  console.log(`graph: ${states.size} states, ${run.durationMs} ms`);
  return { states, next };
}

/// One case for each step that delivers a prompt with a bound mention.
function casesOf(graph: Awaited<ReturnType<typeof loadGraph>>): Case[] {
  const cases = new Map<string, Case>();
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      if (edge.label !== "StartTurn" && edge.label !== "SteerJoin") continue;
      const before = graph.states.get(from)!;
      const after = graph.states.get(edge.to)!;
      const known = new Set(before.delivered.map((d) => JSON.stringify(d)));
      for (const delivery of after.delivered) {
        if (known.has(JSON.stringify(delivery))) continue;
        const bound = delivery.refs.filter((ref) => ref.status !== "plain");
        if (bound.length === 0) continue;
        const item: Case = {
          open: [...before.alive].sort(),
          refs: bound.map((ref) => ref.chosen),
          statuses: bound.map((ref) => ref.status),
          at: `${from} -${edge.label}-> ${edge.to}`,
        };
        cases.set(`${item.open}|${item.refs}|${item.statuses}`, item);
      }
    }
  }
  return [...cases.values()];
}

function walk(bin: string, cases: Case[]): string | null {
  const input = cases.map((c) => `open=${c.open.join(",")}|refs=${c.refs.join(",")}`).join("\n") + "\n";
  const run = Bun.spawnSync([bin], { stdin: new TextEncoder().encode(input), stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) return `lab exited ${run.exitCode}: ${new TextDecoder().decode(run.stderr)}`;
  const lines = new TextDecoder().decode(run.stdout).trim().split("\n");
  for (const [index, item] of cases.entries()) {
    const want = `${item.statuses.join(",")}|lines=${item.refs.length}`;
    if (lines[index] !== want) return `at ${item.at}: open=[${item.open}] refs=[${item.refs}]: model ${want}, code ${lines[index]}`;
  }
  return null;
}

const out = outDir("subagent-mention");
const graph = await loadGraph(out);
const cases = casesOf(graph);
if (cases.length === 0) fail(1, "the model delivered no bound mention; the walk checks nothing");
const mismatch = walk(buildLab(out, "lab"), cases);
if (mismatch) fail(1, `mismatch: ${mismatch}`);
console.log(`ok: ${cases.length} distinct deliveries matched the model`);

if (process.argv.includes("--self-check")) {
  let missed = 0;
  for (const mutation of Mutations) {
    const caught = walk(buildLab(out, mutation.name, mutation), cases);
    console.log(`${caught ? "caught" : "MISSED"} ${mutation.name}${caught ? `: ${caught}` : ""}`);
    if (!caught) missed += 1;
  }
  if (missed > 0) fail(1, `${missed} planted bug(s) not caught`);
}
