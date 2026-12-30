// bun run.ts [name...] [--fx before,fix] [--times 20] [--jobs 8] [--quiet] [--against fix]
// Runs the stories, and exits with 1 when one breaks. With --against, only a
// new problem counts: a story that holds on that version of fx, or a cost that
// grew more than its limit. It exits with 2 when a run did not work.
import { appendFileSync, mkdirSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Fx, type Setup } from "./fx";
import { compare, draw } from "./tree";

/// `tree` compares what fx did in each turn (tree.ts), after `fx.look()`.
/// `screens` wants the texts in this order in the screens that fx drew.
/// `cost` keeps a number, such as memory, to compare between versions of fx.
/// `limit` is how many percent it may grow, a bit above what it moves alone.
export type Check = { result(what: string, ok: boolean): void; way(what: string, ok: boolean): void; tree(expected: string): void; screens(drawn: string[], texts: string[]): void; cost(what: string, value: number, limit: number): void };
/// `times` is how often a story runs with --against, which compares the middle
/// value of its costs.
export type Story = { name: string; setup?: Setup; times?: number; run(fx: Fx, check: Check): Promise<void> };

const option = (name: string, other: string) => { const i = process.argv.indexOf(`--${name}`); return i < 0 ? other : process.argv.splice(i, 2)[1]!; };
const builds = option("fx", "release").split(","), times = Number(option("times", "1")), jobs = Number(option("jobs", "7")), against = option("against", "");
const quiet = process.argv.includes("--quiet") && !!process.argv.splice(process.argv.indexOf("--quiet"), 1);
const wanted = process.argv.slice(2), folder = join(import.meta.dir, "stories");

const stories: Story[] = [];
for (const file of readdirSync(folder).sort()) {
  const all: Story[] = (await import(join(folder, file))).default;
  stories.push(...all.filter((s) => !wanted.length || wanted.some((w) => file.startsWith(w) || s.name.startsWith(`${w}:`) || (!/\d$/.test(w) && s.name.startsWith(w)))));
}

/// Keeps what a broken run left, to read later.
async function keep(box: Fx, name: string): Promise<string> {
  const to = join(import.meta.dir, "out", name), files: string[] = [];
  mkdirSync(to, { recursive: true });
  const save = async (file: string, text: () => Promise<string> | string) => { try { writeFileSync(join(to, file), await text()); files.push(file); } catch {} };
  await save("tree.txt", async () => { await box.look(); return draw(box.timeline); });
  await save("screens.txt", async () => (await box.screens()).map((s, i) => `--- screen ${i + 1}\n${s}`).join("\n"));
  await save("log.txt", () => box.box.read("/box/run/trace"));
  await save("model.txt", () => box.box.read("/box/run/seen"));
  return `  kept    out/${name}: ${files.join(", ") || "nothing"}`;
}

/// `error` means that the run did not work, so it says nothing about fx.
type Run = { fx: string; story: Story; ok: boolean; error: boolean; seconds: number; lines: string[]; costs: Record<string, number> };
async function one(fx: string, story: Story, id: string): Promise<Run> {
  const began = Date.now(), lines: string[] = [], kinds = new Set<string>(), costs: Record<string, number> = {};
  let ok = true, error = false, box: Fx | undefined;
  const check = (kind: "result" | "way" | "screen") => (what: string, good: boolean) => { kinds.add(kind); ok &&= good; lines.push(`  ${kind.padEnd(6)}  ${good ? "ok    " : "BROKEN"}  ${what}`); };
  const tree = (expected: string) => {
    const wrong = compare(box!.timeline, expected);
    check("way")("fx did each step, in order", !wrong);
    if (wrong) lines.push(wrong.replaceAll(/^/gm, "            "));
  };
  const screens = (drawn: string[], texts: string[]) => {
    let from = 0;
    const missing = texts.find((text) => { const at = drawn.findIndex((s, i) => i >= from && s.includes(text)); from = at; return at < 0; });
    check("screen")(`of ${drawn.length} screens, some show ${texts.join(", then ")}${missing ? `, but "${missing}" is missing there` : ""}`, missing === undefined);
  };
  const limitMs = Number(process.env.SIM_LIMIT_MS) || 240_000;
  let timedOut = false;
  const limit = Bun.sleep(limitMs).then(() => { timedOut = true; throw new Error(`no end after ${Math.round(limitMs / 1000)} real seconds, at: ${box?.box.doing.slice(0, 150) ?? "start"}`); });
  try {
    const started = Fx.start({ ...story.setup, fx }, id);
    started.then((late) => { if (timedOut) late.stop().catch(() => {}); }, () => {});
    box = await Promise.race([started, limit]);
    await Promise.race([story.run(box, { result: check("result"), way: check("way"), tree, screens, cost: (what, value, limit) => { costs[what] = value; limits[what] = limit; lines.push(`  cost            ${what}: ${Math.round(value)}`); } }), limit]);
    if (await box.crashed()) check("result")("fx crashed", false); // checked after every story
    if (!kinds.has("result") || !kinds.has("way")) { ok = false; lines.push("  this story must check the result and the way"); }
  } catch (why) {
    ok = false;
    error = true;
    lines.push(`  stopped  ${why}`);
  }
  limit.catch(() => {});
  if (!ok && box) lines.push(await keep(box, `${fx.replace(":", "-")}-${story.name.split(":")[0]}-${id.split("-").slice(1).join("-")}`));
  await box?.stop();
  return { fx, story, ok, error, seconds: (Date.now() - began) / 1000, lines, costs };
}

rmSync(join(import.meta.dir, "out"), { recursive: true, force: true });
const began = Date.now(), runs: Run[] = [];
const word = (r: Run) => (r.ok ? "holds" : r.error ? "ERROR" : "BROKEN");
const middle = (all: number[]) => all.sort((a, b) => a - b)[all.length >> 1]!;
const limits: Record<string, number> = {}, problems: string[] = [], id = (s: Story) => s.name.split(":")[0]!;
const todo = builds.flatMap((fx) => stories.flatMap((story) => Array.from({ length: Math.max(times, against ? (story.times ?? 1) : 1) }, () => ({ fx, story }))));
let next = 0;
await Promise.all(Array.from({ length: Math.min(jobs, todo.length) }, async () => {
  while (next < todo.length) {
    const n = next++, { fx, story } = todo[n]!;
    let run = await one(fx, story, `${process.pid}-${n}`);
    if (run.error) { // it says nothing about fx, so it gets one more try
      const why = run.lines.at(-1);
      run = await one(fx, story, `${process.pid}-${n}-again`);
      run.lines.push(`  the first try${why}`);
    }
    runs.push(run);
    if (!quiet || !run.ok) console.log(`${fx}  ${story.name}  ${word(run)}  (${run.seconds.toFixed(0)} s)\n${run.lines.join("\n")}\n`);
  }
}));

if (todo.length > 1) {
  console.log(`${"fx".padEnd(26)}${stories.map((s) => id(s).padEnd(10)).join("")}`);
  for (const fx of builds) console.log(`${fx.padEnd(26)}${stories.map((s) => { const all = runs.filter((r) => r.fx === fx && r.story === s), good = all.filter((r) => r.ok).length; return (all.length > 1 ? `${good}/${all.length}` : word(all[0]!)).padEnd(10); }).join("")}`);
  for (const what of new Set(runs.flatMap((r) => Object.keys(r.costs)))) {
    console.log(`\n${what}`);
    for (const fx of builds) {
      const of = (name: string) => runs.filter((r) => r.fx === name && what in r.costs).map((r) => r.costs[what]!);
      const all = of(fx).sort((a, b) => a - b), more = against && all.length ? (middle(all) / middle(of(against)) - 1) * 100 : 0;
      if (more > limits[what]!) problems.push(`${fx}: ${what} grew ${more.toFixed(1)}%`);
      if (all.length) console.log(`  ${fx.padEnd(26)}${all.map((v) => Math.round(v)).join("  ")}${against && fx !== against ? `   ${more >= 0 ? "+" : ""}${more.toFixed(1)}%${more > limits[what]! ? "  BROKEN" : ""}` : ""}`);
    }
  }
  console.log(`${runs.length} runs in ${((Date.now() - began) / 1000).toFixed(0)} s, about ${(runs.reduce((a, r) => a + r.seconds, 0) / runs.length).toFixed(0)} s each`);
}
for (const run of runs) {
  if (run.ok || run.error || run.fx === against) continue;
  const old = runs.filter((r) => r.story === run.story && r.fx === against);
  if (!old.length || old.every((r) => r.ok)) problems.push(`${run.fx}: ${run.story.name}\n${run.lines.filter((l) => l.includes("BROKEN")).join("\n")}`);
}
const failed = runs.filter((r) => r.error);
const report = [
  problems.length ? `New problems:\n\n${problems.join("\n")}` : failed.length === runs.length ? "No result." : `No ${against ? `new problem, compared with ${against}` : "problem"}${failed.length ? ", in the runs that worked" : ""}.`,
  ...(failed.length ? [`These runs did not work:\n\n${failed.map((r) => `${r.fx}: ${r.story.name}\n${r.lines.filter((l) => l.startsWith("  stopped")).at(-1)!.split("\n")[0]}`).join("\n")}`] : []),
].join("\n\n");
if (todo.length > 1) console.log(`\n${report}`);
if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, `### Simulator on ${process.platform === "darwin" ? "macOS" : "Linux"}\n\n\`\`\`\n${report}\n\`\`\`\n`);
process.exit(problems.length ? 1 : failed.length ? 2 : 0);
