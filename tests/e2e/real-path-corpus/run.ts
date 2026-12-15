// Runs the real-path regression corpus: every selected case, once per split,
// against the fx under test, and prints one row per case with its time.
//
//   bun tests/e2e/real-path-corpus/run.ts                     every case
//   bun tests/e2e/real-path-corpus/run.ts --cases C01,C21     some cases
//   bun tests/e2e/real-path-corpus/run.ts --changed-from <ref> the cases whose files changed since <ref>
//   bun tests/e2e/real-path-corpus/run.ts --fx <path>         run another fx build (the screen and
//                                                             the saved session are still read with this checkout's fx)
//   bun tests/e2e/real-path-corpus/run.ts --select --changed-from <ref>
//                                                             print the selected case ids as cases=<ids>, for CI
//   bun tests/e2e/real-path-corpus/run.ts --check-map         fail when a path map glob matches no file
//   --repeat <n>, --jobs <n>, --report <path.json>, --list
import { execFileSync } from "node:child_process";
import { appendFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { FX_BIN, REPO_ROOT } from "../../evals/eval-helpers";
import { killLiveTmuxSessions } from "../tmux-helpers";
import { cases } from "./cases";
import type { Case, Evidence } from "./lib/case";
import { Run } from "./lib/run";
import { selectByChange, staleGlobs } from "./lib/select";

type Result = { id: string; split: string; repeat: number; ok: boolean; ms: number; error?: string; root?: string; evidence?: Evidence };

function argValue(name: string): string | undefined {
  const index = process.argv.indexOf(name);
  return index >= 0 ? process.argv[index + 1] : undefined;
}

function changedFiles(base: string): string[] {
  return execFileSync("git", ["diff", "--name-only", `${base}...HEAD`], { cwd: REPO_ROOT, encoding: "utf8" })
    .split("\n")
    .filter((line) => line.length > 0);
}

async function withTimeout<T>(work: Promise<T>, ms: number, what: string): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${what} took longer than ${ms} ms`)), ms);
  });
  try {
    return await Promise.race([work, timeout]);
  } finally {
    clearTimeout(timer);
  }
}

async function runOne(entry: Case, split: string, repeat: number, bin: string, keep: boolean): Promise<Result> {
  const run = new Run(entry.id, split);
  const notes: string[] = [];
  const started = performance.now();
  try {
    const evidence = await withTimeout(
      entry.run({ bin, run, split, note: (text) => notes.push(text) }),
      entry.timeoutMs ?? 90_000,
      `${entry.id} ${split}`,
    );
    const ms = Math.round(performance.now() - started);
    if (!keep) run.remove();
    return { id: entry.id, split, repeat, ok: true, ms, evidence, root: keep ? run.root : undefined };
  } catch (error) {
    const ms = Math.round(performance.now() - started);
    const message = error instanceof Error ? (error.stack ?? error.message) : String(error);
    return { id: entry.id, split, repeat, ok: false, ms, error: [message, ...notes].join("\n"), root: run.root };
  }
}

/// Every split of a case that sets `sameAcrossSplits` must show the rows its
/// first split showed, within one repeat.
function splitDisagreement(entry: Case, results: readonly Result[]): string | undefined {
  if (!entry.sameAcrossSplits) return undefined;
  for (const repeat of new Set(results.map((result) => result.repeat))) {
    const passed = results.filter((result) => result.repeat === repeat && result.ok && result.evidence?.rows);
    const first = passed[0];
    for (const other of passed.slice(1)) {
      if (JSON.stringify(other.evidence!.rows) !== JSON.stringify(first!.evidence!.rows)) {
        return `split ${other.split} drew other rows than split ${first!.split}:\n${first!.split}:\n${first!.evidence!.rows!.join("\n")}\n${other.split}:\n${other.evidence!.rows!.join("\n")}`;
      }
    }
  }
  return undefined;
}

async function main(): Promise<number> {
  if (process.argv.includes("--check-map")) {
    const files = execFileSync("git", ["ls-files"], { cwd: REPO_ROOT, encoding: "utf8" }).split("\n").filter(Boolean);
    const stale = staleGlobs(files, cases);
    for (const glob of stale) console.log(`stale path map glob: ${glob}`);
    return stale.length === 0 ? 0 : 1;
  }
  if (process.argv.includes("--list")) {
    for (const entry of cases) console.log(`${entry.id}\t${entry.bugs.join(" ")}\t${entry.title}`);
    return 0;
  }
  const bin = resolve(argValue("--fx") ?? FX_BIN);
  const repeats = Number(argValue("--repeat") ?? 1);
  const jobs = Number(argValue("--jobs") ?? 3);
  const keep = process.argv.includes("--keep");
  const only = argValue("--cases")?.split(",");
  const base = argValue("--changed-from");
  let selected = only ? cases.filter((entry) => only.includes(entry.id)) : [...cases];
  if (base) {
    const changed = changedFiles(base);
    selected = selectByChange(changed, selected);
    // A case of a bug still open fails until its fix lands: CI leaves it out.
    const open = selected.filter((entry) => entry.openBug);
    selected = selected.filter((entry) => !entry.openBug);
    console.error(`${changed.length} changed files select ${selected.length + open.length} of ${cases.length} cases`);
    for (const entry of open) console.error(`skip ${entry.id}: open bug ${entry.openBug}`);
  }
  if (process.argv.includes("--select")) {
    console.log(`cases=${selected.map((entry) => entry.id).join(",")}`);
    return 0;
  }
  if (selected.length === 0) {
    console.log("No case covers the changed files.");
    return 0;
  }

  const queue = selected.flatMap((entry) =>
    Array.from({ length: repeats }, (_, repeat) => entry.splits.map((split) => ({ entry, split, repeat }))).flat()
  );
  const results: Result[] = [];
  const started = performance.now();
  await Promise.all(Array.from({ length: Math.max(1, jobs) }, async () => {
    for (let job = queue.shift(); job; job = queue.shift()) {
      const result = await runOne(job.entry, job.split, job.repeat, bin, keep);
      results.push(result);
      console.log(`${result.ok ? "pass" : "FAIL"} ${job.entry.id} ${job.split} #${job.repeat + 1} ${result.ms} ms${result.ok ? "" : `\n${result.error}\n  kept: ${result.root}`}`);
    }
  }));

  let failed = 0;
  const rows: string[] = [];
  const report: object[] = [];
  for (const entry of selected) {
    const mine = results.filter((result) => result.id === entry.id);
    const disagreement = splitDisagreement(entry, mine);
    const ok = mine.every((result) => result.ok) && disagreement === undefined;
    const ms = mine.reduce((sum, result) => sum + result.ms, 0);
    const verdict = entry.openBug ? (ok ? `OPEN BUG ${entry.openBug} NOW PASSES` : `fails as expected (open ${entry.openBug})`) : ok ? "pass" : "FAIL";
    if (!ok && !entry.openBug) failed += 1;
    if (disagreement) console.log(`FAIL ${entry.id}: ${disagreement}`);
    rows.push(`${entry.id.padEnd(4)} ${verdict.padEnd(40)} ${String(mine.filter((result) => result.ok).length).padStart(3)}/${String(mine.length).padEnd(3)} ${(ms / 1000).toFixed(1).padStart(6)} s  ${entry.title}`);
    report.push({ id: entry.id, bugs: entry.bugs, ok, openBug: entry.openBug ?? null, runs: mine.length, passed: mine.filter((result) => result.ok).length, ms, disagreement: disagreement ?? null, failures: mine.filter((result) => !result.ok).map((result) => ({ split: result.split, repeat: result.repeat, error: result.error?.split("\n").slice(0, 12).join("\n") })) });
  }
  const wall = (performance.now() - started) / 1000;
  console.log(`\ncase verdict                                    runs     time  title\n${rows.join("\n")}`);
  console.log(`\n${selected.length} cases, ${results.length} runs, ${failed} failed, ${wall.toFixed(1)} s wall with ${jobs} jobs, fx: ${bin}`);
  const summary = process.env.GITHUB_STEP_SUMMARY;
  if (summary) {
    const table = selected.map((entry) => {
      const mine = results.filter((result) => result.id === entry.id);
      const ok = mine.every((result) => result.ok) && splitDisagreement(entry, mine) === undefined;
      return `| ${entry.id} | ${ok ? "pass" : "FAIL"} | ${mine.length} | ${(mine.reduce((sum, result) => sum + result.ms, 0) / 1000).toFixed(1)} s | ${entry.title} |`;
    });
    appendFileSync(summary, `### Real-path corpus\n\n| Case | Result | Runs | Time | Title |\n|---|---|---|---|---|\n${table.join("\n")}\n\n${selected.length} cases, ${wall.toFixed(1)} s wall with ${jobs} jobs.\n`);
  }
  const reportPath = argValue("--report");
  if (reportPath) writeFileSync(reportPath, `${JSON.stringify({ fx: bin, wallSeconds: wall, jobs, cases: report }, null, 2)}\n`);
  return failed === 0 ? 0 : 1;
}

const status = await main();
// A case that timed out or failed in its own cleanup can leave its tmux
// session running: stop every session this process started.
await killLiveTmuxSessions().catch((error) => console.error(`cleanup: ${error}`));
process.exit(status);
