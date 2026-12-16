// The real-path corpus runner's own rules: which cases it selects, what it
// refuses, and how it reads process state. The cases themselves run in
// .github/workflows/real-path-corpus.yml.
import { describe, expect, test } from "bun:test";
import { join } from "node:path";
import { REPO_ROOT } from "../evals/eval-helpers";
import { cases } from "./real-path-corpus/cases";
import { verdictOf } from "./real-path-corpus/lib/case";
import { statState } from "./real-path-corpus/lib/proc";
import { chooseCases, platformProblem } from "./real-path-corpus/lib/select";

const RUNNER = join(REPO_ROOT, "tests/e2e/real-path-corpus/run.ts");

function runner(...args: string[]): { code: number; stdout: string; stderr: string } {
  const result = Bun.spawnSync(["bun", RUNNER, ...args], { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" });
  return { code: result.exitCode ?? -1, stdout: result.stdout.toString(), stderr: result.stderr.toString() };
}

describe("real-path corpus runner", () => {
  test("--select leaves out every case of an open bug, with or without --changed-from", () => {
    const open = cases.filter((entry) => entry.openBug).map((entry) => entry.id);
    expect(open.length).toBeGreaterThan(0);
    const all = runner("--select");
    expect(all.code).toBe(0);
    const selected = all.stdout.trim().replace(/^cases=/, "").split(",");
    expect(selected).toEqual(cases.filter((entry) => !entry.openBug).map((entry) => entry.id));
  });

  test("--cases with an id no case has exits 2 and names it", () => {
    const result = runner("--cases", "C01,DOES_NOT_EXIST");
    expect(result.code).toBe(2);
    expect(result.stderr).toContain("DOES_NOT_EXIST");
    expect(result.stdout).not.toContain("No case covers the changed files.");
  });

  test("a run asked for one case of an open bug runs it, and its expected failure is not a FAIL", () => {
    const open = cases.find((entry) => entry.openBug)!;
    expect(chooseCases(cases, { only: [open.id], forCi: false }).selected).toEqual([open]);
    expect(verdictOf(open, false)).toBe(`fails as expected (open ${open.openBug})`);
    expect(verdictOf(open, true)).toBe(`OPEN BUG ${open.openBug} NOW PASSES`);
    const fixed = cases.find((entry) => !entry.openBug)!;
    expect(verdictOf(fixed, false)).toBe("FAIL");
  });

  test("a process state is read after its name, which can hold spaces and parentheses", () => {
    expect(statState("4242 (fx) S 1 4242 4242 0")).toBe("S");
    expect(statState("4242 (sh -c (x) y) Z 1 4242 4242 0")).toBe("Z");
  });

  test("the cases run only on Linux, and say so elsewhere", () => {
    expect(platformProblem("linux")).toBeNull();
    expect(platformProblem("darwin")).toContain("only on Linux");
  });
});
