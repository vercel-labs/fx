import { describe, expect, test } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative } from "node:path";
import { buildShardPlan, restrictToFiles, selectShard, shardUnits } from "./ci-shards";
import { parsePart } from "./e2e-part";
import { processEnvFxLaunchLines, wholeEnvTmuxLines } from "./whole-env-scan";

const files = ["a.test.ts", "b.test.ts", "c.test.ts", "d.test.ts"];

// The --shard-count a workflow gives ci-shards.ts, as written in its step.
const JOB_TOTAL = '"${{ strategy.job-total }}"';

// The words of each command in the shell script `script`, as the shell splits
// them, each word as written, quotes included. A comment is left out, a line
// that ends with `\` goes on in the next one, and a command ends at a line
// break, `;`, `&`, or `|`.
function shellCommands(script: string): string[][] {
  const commands: string[][] = [];
  let words: string[] = [];
  let word = "";
  let quote: string | undefined;
  const endWord = () => {
    if (word !== "") words.push(word);
    word = "";
  };
  const endCommand = () => {
    endWord();
    if (words.length > 0) commands.push(words);
    words = [];
  };
  for (let i = 0; i < script.length; i += 1) {
    const c = script[i]!;
    if (quote !== undefined) {
      word += c;
      if (c === "\\" && quote === '"') {
        word += script[i + 1] ?? "";
        i += 1;
      } else if (c === quote) {
        quote = undefined;
      }
    } else if (c === "\\" && script[i + 1] === "\n") {
      endWord();
      i += 1;
    } else if (c === "\\") {
      word += c + (script[i + 1] ?? "");
      i += 1;
    } else if (c === "'" || c === '"') {
      quote = c;
      word += c;
    } else if (c === "#" && word === "") {
      while (i + 1 < script.length && script[i + 1] !== "\n") i += 1;
    } else if ("\n;&|".includes(c)) {
      endCommand();
    } else if (c === " " || c === "\t") {
      endWord();
    } else {
      word += c;
    }
  }
  endCommand();
  return commands;
}

// For each command in the shell script `run` that runs ci-shards.ts, the word
// it passes after --shard-count, or null when it passes none.
function plannerShardCounts(run: string): Array<string | null> {
  const counts: Array<string | null> = [];
  for (const words of shellCommands(run)) {
    const planner = words.findIndex((word) => word.includes("ci-shards.ts"));
    if (planner < 0) continue;
    const flag = words.indexOf("--shard-count", planner + 1);
    counts.push(flag < 0 ? null : words[flag + 1] ?? null);
  }
  return counts;
}

describe("CI shard planner", () => {
  test("assigns descending weights to the lightest shard deterministically", () => {
    const manifest = [
      { file: "d.test.ts", weight: 3 },
      { file: "b.test.ts", weight: 7 },
      { file: "a.test.ts", weight: 9 },
      { file: "c.test.ts", weight: 5 },
    ];

    const first = buildShardPlan(files, manifest, 2);
    const second = buildShardPlan([...files].reverse(), [...manifest].reverse(), 2);

    expect(first).toEqual({
      shards: [
        ["a.test.ts", "d.test.ts"],
        ["b.test.ts", "c.test.ts"],
      ],
      totals: [12, 12],
    });
    expect(second).toEqual(first);
  });

  test("uses filename and shard index to break equal-weight ties", () => {
    expect(buildShardPlan(files, [
      { file: "d.test.ts", weight: 1 },
      { file: "c.test.ts", weight: 1 },
      { file: "b.test.ts", weight: 5 },
      { file: "a.test.ts", weight: 5 },
    ], 2)).toEqual({
      shards: [
        ["a.test.ts", "c.test.ts"],
        ["b.test.ts", "d.test.ts"],
      ],
      totals: [6, 6],
    });
  });

  test("rejects missing and stale manifest entries", () => {
    expect(() => buildShardPlan(files, [
      { file: "a.test.ts", weight: 1 },
      { file: "b.test.ts", weight: 1 },
      { file: "c.test.ts", weight: 1 },
    ], 2)).toThrow("missing manifest entry: d.test.ts");

    expect(() => buildShardPlan(files, [
      ...files.map((file) => ({ file, weight: 1 })),
      { file: "removed.test.ts", weight: 1 },
    ], 2)).toThrow("stale manifest entry: removed.test.ts");
  });

  test("rejects duplicate filenames and invalid weights", () => {
    expect(() => buildShardPlan(files, [
      ...files.map((file) => ({ file, weight: 1 })),
      { file: "a.test.ts", weight: 2 },
    ], 2)).toThrow("duplicate manifest entry: a.test.ts");

    for (const weight of [0, -1, 1.5, Number.NaN]) {
      expect(() => buildShardPlan(files, files.map((file) => ({
        file,
        weight: file === "a.test.ts" ? weight : 1,
      })), 2)).toThrow("weight must be a positive integer: a.test.ts");
    }
  });

  test("plans an entry with parts as one unit per part, each with an equal share of the weight", () => {
    expect(buildShardPlan(files, [
      { file: "a.test.ts", weight: 9, parts: 2 },
      { file: "b.test.ts", weight: 4 },
      { file: "c.test.ts", weight: 3 },
      { file: "d.test.ts", weight: 2 },
    ], 2)).toEqual({
      shards: [
        ["a.test.ts#1/2", "b.test.ts"],
        ["a.test.ts#2/2", "c.test.ts", "d.test.ts"],
      ],
      totals: [9, 10],
    });
    expect(shardUnits({ file: "a.test.ts", weight: 9, parts: 1 })).toEqual([{ unit: "a.test.ts", weight: 9 }]);
  });

  test("rejects parts that are not a positive integer", () => {
    for (const parts of [0, -1, 1.5, Number.NaN, "2"]) {
      expect(() => buildShardPlan(files, files.map((file) => ({
        file,
        weight: 1,
        ...(file === "a.test.ts" ? { parts } : {}),
      })), 2)).toThrow("parts must be a positive integer: a.test.ts");
    }
  });

  test("rejects invalid shard counts, empty shards, and invalid indices", () => {
    const manifest = files.map((file) => ({ file, weight: 1 }));
    expect(() => buildShardPlan(files, manifest, 0)).toThrow(
      "shard count must be a positive integer",
    );
    expect(() => buildShardPlan(files, manifest, 5)).toThrow(
      "shard 4 is empty",
    );

    const plan = buildShardPlan(files, manifest, 2);
    expect(() => selectShard(plan, -1)).toThrow("invalid shard index: -1");
    expect(() => selectShard(plan, 2)).toThrow("invalid shard index: 2");
  });

  test("assigns the discovered set exactly once", () => {
    const plan = buildShardPlan(files, [
      { file: "a.test.ts", weight: 13 },
      { file: "b.test.ts", weight: 8 },
      { file: "c.test.ts", weight: 5 },
      { file: "d.test.ts", weight: 3 },
    ], 3);
    const assigned = plan.shards.flat().sort();

    expect(assigned).toEqual(files);
    expect(new Set(assigned).size).toBe(files.length);
    expect(selectShard(plan, 0)).toEqual(plan.shards[0]);
  });

  // A shard count written in a workflow can disagree with its matrix: a count
  // above the number of shards that run leaves the files of the missing
  // shards unrun. strategy.job-total is the number of shards that run.
  test("every workflow gives ci-shards.ts its matrix's shard count, and none sets SHARD_COUNT", () => {
    type Env = Record<string, unknown> | null | undefined;
    const setsCount = (env: Env) => env !== undefined && env !== null && Object.hasOwn(env, "SHARD_COUNT");
    const workflows = join(import.meta.dir, "..", "..", ".github", "workflows");
    const problems: string[] = [];
    let planners = 0;
    for (const file of readdirSync(workflows).filter((name) => /\.ya?ml$/.test(name)).sort()) {
      const workflow = Bun.YAML.parse(readFileSync(join(workflows, file), "utf8")) as {
        env?: Env;
        jobs?: Record<string, { env?: Env; steps?: Array<{ name?: string; env?: Env; run?: string }> }>;
      };
      if (setsCount(workflow.env)) problems.push(`${file}: env sets SHARD_COUNT`);
      for (const [id, job] of Object.entries(workflow.jobs ?? {})) {
        if (setsCount(job.env)) problems.push(`${file} ${id}: env sets SHARD_COUNT`);
        for (const step of job.steps ?? []) {
          if (setsCount(step.env)) problems.push(`${file} ${id} "${step.name}": env sets SHARD_COUNT`);
          for (const count of plannerShardCounts(step.run ?? "")) {
            planners += 1;
            if (count !== JOB_TOTAL) {
              problems.push(`${file} ${id} "${step.name}": ci-shards.ts gets --shard-count ${count ?? "(none)"}, not ${JOB_TOTAL}`);
            }
          }
        }
      }
    }
    expect(planners).toBeGreaterThanOrEqual(2);
    expect(problems).toEqual([]);
  });

  // The check above reads the command that runs ci-shards.ts, so the right
  // text in a comment or in another command does not hide a wrong count.
  test("the shard-count check reads each ci-shards.ts command as the shell runs it", () => {
    const shapes = {
      macosStep: `bun ci-shards.ts --shard-count ${JOB_TOTAL} --shard-index "$SHARD_INDEX" \\\n  --only macos-platform-tests.json --weights macos-shard-weights.json > "$RUNNER_TEMP/fx-macos-shard.txt"`,
      linuxStep: [
        `selected=()`,
        `bun ci-shards.ts \\`,
        `  --shard-count ${JOB_TOTAL} \\`,
        `  --shard-index "$SHARD_INDEX" > "$selection_file"`,
        `printf 'Running E2E shard %s/%s (%s files):\\n' "$((SHARD_INDEX + 1))" ${JOB_TOTAL} "\${#selected[@]}"`,
      ].join("\n"),
      commentBeside: `# --shard-count ${JOB_TOTAL}\nbun ci-shards.ts --shard-count 8 --shard-index "$SHARD_INDEX"`,
      commentAfter: `bun ci-shards.ts --shard-count 8 --shard-index "$SHARD_INDEX"  # --shard-count ${JOB_TOTAL}`,
      otherCommand: `echo --shard-count ${JOB_TOTAL}; bun ci-shards.ts --shard-count "$SHARD_COUNT" --shard-index 0`,
      noCount: `bun ci-shards.ts --shard-index "$SHARD_INDEX"`,
      onlyInComment: `# bun ci-shards.ts --shard-count ${JOB_TOTAL}`,
      hashInQuotes: `printf '%s # text\\n' x; bun ci-shards.ts --shard-count ${JOB_TOTAL} --shard-index 0`,
    };
    expect(Object.fromEntries(Object.entries(shapes).map(([name, run]) => [name, plannerShardCounts(run)]))).toEqual({
      macosStep: [JOB_TOTAL],
      linuxStep: [JOB_TOTAL],
      commentBeside: ["8"],
      commentAfter: ["8"],
      otherCommand: ['"$SHARD_COUNT"'],
      noCount: [null],
      onlyInComment: [],
      hashInQuotes: [JOB_TOTAL],
    });
  });

  test("an exact relative path does not select a colliding Bun test basename", () => {
    const root = mkdtempSync(join(tmpdir(), "fx-ci-shard-exact-path-"));
    const marker = join(root, "loaded.txt");
    const exact = "gateway-stream-lifecycle.test.ts";
    const collision = "tui-gateway-stream-lifecycle.test.ts";
    try {
      for (const [filename, label] of [[exact, "exact"], [collision, "collision"]]) {
        writeFileSync(
          join(root, filename),
          `import { appendFileSync } from "node:fs";\n` +
            `appendFileSync(${JSON.stringify(marker)}, ${JSON.stringify(`${label}\n`)});\n` +
            `import { test } from "bun:test";\n` +
            `test("fixture", () => {});\n`,
        );
      }

      const result = Bun.spawnSync({
        cmd: [
          process.execPath,
          "test",
          `./${exact}`,
        ],
        cwd: root,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(result.exitCode).toBe(0);
      expect(readFileSync(marker, "utf8")).toBe("exact\n");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("macOS platform E2E list", () => {
  const listed: unknown = JSON.parse(
    readFileSync(join(import.meta.dir, "macos-platform-tests.json"), "utf8"),
  );
  const rootTests = readdirSync(import.meta.dir).filter((name) => name.endsWith(".test.ts"));

  test("names existing root E2E files once, in sorted order", () => {
    expect(Array.isArray(listed)).toBe(true);
    const names = listed as string[];
    expect(names.length).toBeGreaterThan(0);
    for (const name of names) expect(rootTests).toContain(name);
    expect(names).toEqual([...new Set(names)].sort());
  });

  test("includes every E2E file that branches on the platform", () => {
    const platformBranch = /\bplatform(\(\))?\s*[!=]==\s*["'](darwin|linux)["']/;
    const missing = rootTests.filter((name) =>
      platformBranch.test(readFileSync(join(import.meta.dir, name), "utf8")) &&
      !(listed as string[]).includes(name)
    );
    expect(missing).toEqual([]);
  });

  test("plans the listed files with their checked-in weights", () => {
    const manifest = [
      { file: "a.test.ts", weight: 9 },
      { file: "b.test.ts", weight: 7 },
      { file: "c.test.ts", weight: 5 },
      { file: "d.test.ts", weight: 3 },
    ];

    const restricted = restrictToFiles(files, manifest, ["d.test.ts", "b.test.ts", "c.test.ts"]);
    const plan = buildShardPlan(restricted.files, restricted.manifest, 2);

    expect(plan).toEqual({
      shards: [["b.test.ts"], ["c.test.ts", "d.test.ts"]],
      totals: [7, 8],
    });
  });

  test("rejects empty, unknown, and duplicate listed files", () => {
    const manifest = files.map((file) => ({ file, weight: 1 }));

    expect(() => restrictToFiles(files, manifest, [])).toThrow("non-empty array");
    expect(() => restrictToFiles(files, manifest, ["z.test.ts"])).toThrow("not a discovered test");
    expect(() => restrictToFiles(files, manifest, ["a.test.ts", "a.test.ts"])).toThrow("duplicate");
  });

  test("macos-shard-weights.json lists exactly the macOS platform tests with positive integer weights", () => {
    const weights: unknown = JSON.parse(
      readFileSync(join(import.meta.dir, "macos-shard-weights.json"), "utf8"),
    );
    expect(Array.isArray(weights)).toBe(true);
    const entries = weights as Array<{ file: string; weight: number }>;
    const weightFiles = entries.map((entry) => entry.file);
    expect(weightFiles).toEqual([...(listed as string[])].sort());
    for (const entry of entries) {
      expect(Number.isSafeInteger(entry.weight)).toBe(true);
      expect(entry.weight).toBeGreaterThan(0);
    }
  });

  // ci-run-files.sh runs a failed file or part a second time, so each macOS
  // shard must fit its job's time limit with one more run of its biggest one.
  // On macOS CI the steps before the tests took 51 to 105 s and the native SDK
  // addon step 232 to 303 s.
  test("every macOS shard fits its time limit with one retry of its biggest file", () => {
    const setupSeconds = 150;
    const nativeSdkSeconds = 360;
    const spareSeconds = 600;
    const workflow = Bun.YAML.parse(
      readFileSync(join(import.meta.dir, "..", "..", ".github", "workflows", "macos.yml"), "utf8"),
    ) as {
      jobs: {
        e2e: {
          "timeout-minutes": number;
          steps: Array<{ name?: string; run?: string }>;
          strategy: { matrix: { shard: Array<{ index: number; label: string; native_sdk?: boolean }> } };
        };
      };
    };
    const job = workflow.jobs.e2e;
    const shards = job.strategy.matrix.shard;
    expect(shards.map((shard) => shard.index)).toEqual(shards.map((_, index) => index));
    const runStep = job.steps.find((step) => plannerShardCounts(step.run ?? "").length > 0);
    expect(plannerShardCounts(runStep?.run ?? "")).toEqual([JOB_TOTAL]);
    const limitSeconds = job["timeout-minutes"] * 60;

    const weights = JSON.parse(
      readFileSync(join(import.meta.dir, "macos-shard-weights.json"), "utf8"),
    ) as Array<{ file: string; weight: number; parts?: number }>;
    const weightByUnit = new Map(
      weights.flatMap((entry) => shardUnits({ parts: 1, ...entry })).map((unit) => [unit.unit, unit.weight]),
    );

    const overLimit: Array<{ shard: string; neededSeconds: number; limitSeconds: number }> = [];
    for (const shard of shards) {
      const result = Bun.spawnSync({
        cmd: [
          process.execPath,
          "ci-shards.ts",
          "--shard-count",
          String(shards.length),
          "--shard-index",
          String(shard.index),
          "--only",
          "macos-platform-tests.json",
          "--weights",
          "macos-shard-weights.json",
        ],
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(result.exitCode).toBe(0);
      const units = result.stdout.toString("utf8").trim().split("\n").filter(Boolean);
      expect(units.filter((unit) => !weightByUnit.has(unit))).toEqual([]);
      const fileWeights = units.map((unit) => weightByUnit.get(unit)!);
      const neededSeconds = setupSeconds +
        fileWeights.reduce((sum, weight) => sum + weight, 0) +
        Math.max(...fileWeights) +
        (shard.native_sdk ? nativeSdkSeconds : 0) +
        spareSeconds;
      if (neededSeconds > limitSeconds) overLimit.push({ shard: shard.label, neededSeconds, limitSeconds });
    }

    expect(overLimit).toEqual([]);
  });

  // Tests build fx's environment from process.env, so the part's names must
  // not stay in it.
  test("e2e-part.ts reads FX_E2E_PART and FX_E2E_PART_LIST, then removes them from the environment", () => {
    const root = mkdtempSync(join(tmpdir(), "fx-e2e-part-env-"));
    try {
      const listPath = join(root, "tests.jsonl");
      const seenPath = join(root, "seen.json");
      writeFileSync(listPath, "");
      writeFileSync(
        join(root, "probe.test.ts"),
        [
          `import { writeFileSync } from "node:fs";`,
          `import { test } from ${JSON.stringify(join(import.meta.dir, "e2e-part.ts"))};`,
          `writeFileSync(${JSON.stringify(seenPath)}, JSON.stringify([process.env.FX_E2E_PART ?? null, process.env.FX_E2E_PART_LIST ?? null]));`,
          `test("probe", () => {});`,
        ].join("\n"),
      );
      const result = Bun.spawnSync({
        cmd: [process.execPath, "test", join(root, "probe.test.ts")],
        cwd: root,
        env: { ...process.env, FX_E2E_PART: "1/1", FX_E2E_PART_LIST: listPath },
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(result.exitCode).toBe(0);
      expect(readFileSync(listPath, "utf8")).toBe(`${JSON.stringify("probe")}\n`);
      expect(JSON.parse(readFileSync(seenPath, "utf8"))).toEqual([null, null]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  // e2e-part.ts lists the tests of a part instead of running them when
  // FX_E2E_PART_LIST is set. The parts together must list each test name as
  // many times as the whole file does: no test lost, none run twice.
  test("each file that a weight manifest splits into parts runs every one of its tests in exactly one part", () => {
    const split = new Map<string, { file: string; parts: number }>();
    for (const manifest of ["ci-shard-weights.json", "macos-shard-weights.json"]) {
      const weights = JSON.parse(
        readFileSync(join(import.meta.dir, manifest), "utf8"),
      ) as Array<{ file: string; parts?: number }>;
      for (const { file, parts } of weights) {
        if (parts !== undefined && parts > 1) split.set(`${file}#${parts}`, { file, parts });
      }
    }
    expect(split.size).toBeGreaterThan(0);

    const listTests = (file: string, part: string): string[] => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-part-"));
      try {
        const listPath = join(root, "tests.jsonl");
        writeFileSync(listPath, "");
        const result = Bun.spawnSync({
          cmd: [process.execPath, "test", `./${file}`],
          cwd: import.meta.dir,
          env: { ...process.env, FX_E2E_PART: part, FX_E2E_PART_LIST: listPath },
          stdout: "pipe",
          stderr: "pipe",
        });
        expect(result.exitCode).toBe(0);
        return readFileSync(listPath, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line) as string);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    };

    for (const entry of split.values()) {
      // A test registered through bun:test itself would run in every part.
      expect(readFileSync(join(import.meta.dir, entry.file), "utf8")).not.toContain('from "bun:test"');
      const all = listTests(entry.file, "");
      expect(all.length).toBeGreaterThan(0);
      const parts = Array.from({ length: entry.parts }, (_, index) => listTests(entry.file, `${index + 1}/${entry.parts}`));
      for (const names of parts) expect(names.length).toBeGreaterThan(0);
      expect(parts.flat().sort()).toEqual([...all].sort());
    }
  }, 60_000);

  test("--weights rejects a custom manifest with an extra or missing entry", () => {
    const baseWeights = JSON.parse(
      readFileSync(join(import.meta.dir, "macos-shard-weights.json"), "utf8"),
    ) as Array<{ file: string; weight: number }>;
    const root = mkdtempSync(join(tmpdir(), "fx-ci-shard-weights-"));
    try {
      const extraPath = join(root, "extra.json");
      writeFileSync(
        extraPath,
        JSON.stringify([...baseWeights, { file: "acp.test.ts", weight: 1 }]),
      );
      const extraRun = Bun.spawnSync({
        cmd: [
          process.execPath,
          "ci-shards.ts",
          "--shard-count",
          "2",
          "--shard-index",
          "0",
          "--only",
          "macos-platform-tests.json",
          "--weights",
          extraPath,
        ],
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(extraRun.exitCode).toBe(1);
      expect(extraRun.stderr.toString("utf8")).toContain("stale manifest entry: acp.test.ts");

      const missingPath = join(root, "missing.json");
      writeFileSync(missingPath, JSON.stringify(baseWeights.slice(1)));
      const missingRun = Bun.spawnSync({
        cmd: [
          process.execPath,
          "ci-shards.ts",
          "--shard-count",
          "2",
          "--shard-index",
          "0",
          "--only",
          "macos-platform-tests.json",
          "--weights",
          missingPath,
        ],
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(missingRun.exitCode).toBe(1);
      expect(missingRun.stderr.toString("utf8")).toContain(`missing manifest entry: ${baseWeights[0]!.file}`);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("without --weights, --shard-count 4 matches the default manifest plan for indexes 0..3", () => {
    const defaultManifest: unknown = JSON.parse(
      readFileSync(join(import.meta.dir, "ci-shard-weights.json"), "utf8"),
    );
    const expectedPlan = buildShardPlan(rootTests, defaultManifest, 4);
    for (let index = 0; index < 4; index += 1) {
      const result = Bun.spawnSync({
        cmd: [
          process.execPath,
          "ci-shards.ts",
          "--shard-count",
          "4",
          "--shard-index",
          String(index),
        ],
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(result.exitCode).toBe(0);
      expect(result.stdout.toString("utf8")).toBe(`${selectShard(expectedPlan, index).join("\n")}\n`);
    }
  });

  test("rejects unknown, repeated, and valueless flags while accepting valid forms", () => {
    const runCli = (args: string[]) =>
      Bun.spawnSync({
        cmd: [process.execPath, "ci-shards.ts", ...args],
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });

    const unknown = runCli([
      "--shard-count",
      "2",
      "--shard-index",
      "0",
      "--only",
      "macos-platform-tests.json",
      "--weight",
      "macos-shard-weights.json",
    ]);
    expect(unknown.exitCode).not.toBe(0);
    const unknownLines = unknown.stderr.toString("utf8").trim().split("\n").filter(Boolean);
    expect(unknownLines).toHaveLength(1);
    expect(unknownLines[0]).toContain("--weight");

    for (const [flag, args] of [
      ["--shard-count", ["--shard-count", "4", "--shard-count", "4", "--shard-index", "0"]],
      ["--shard-index", ["--shard-count", "4", "--shard-index", "0", "--shard-index", "1"]],
      ["--only", ["--shard-count", "2", "--shard-index", "0", "--only", "macos-platform-tests.json", "--only", "macos-platform-tests.json"]],
      ["--weights", ["--shard-count", "2", "--shard-index", "0", "--weights", "ci-shard-weights.json", "--weights", "ci-shard-weights.json"]],
    ] as const) {
      const repeated = runCli([...args]);
      expect(repeated.exitCode).not.toBe(0);
      const lines = repeated.stderr.toString("utf8").trim().split("\n").filter(Boolean);
      expect(lines).toHaveLength(1);
      expect(lines[0]).toContain(flag);
    }

    for (const [flag, args] of [
      ["--weights", ["--shard-count", "2", "--shard-index", "0", "--weights"]],
      ["--only", ["--shard-count", "2", "--shard-index", "0", "--only"]],
      ["--shard-count", ["--shard-index", "0", "--shard-count"]],
      ["--shard-index", ["--shard-count", "4", "--shard-index"]],
    ] as const) {
      const missingVal = runCli([...args]);
      expect(missingVal.exitCode).not.toBe(0);
      const lines = missingVal.stderr.toString("utf8").trim().split("\n").filter(Boolean);
      expect(lines).toHaveLength(1);
      expect(lines[0]).toContain(flag);
    }

    for (const [token, args] of [
      ["--shard-index", ["--shard-count", "2", "--shard-index", ""]],
      ["--shard-index", ["--shard-count", "2", "--shard-index", "   "]],
      ["--shard-count", ["--shard-count", "", "--shard-index", "0"]],
      ["extra", ["--shard-count", "2", "--shard-index", "0", "extra"]],
    ] as const) {
      const invalid = runCli([...args]);
      expect(invalid.exitCode).not.toBe(0);
      const lines = invalid.stderr.toString("utf8").trim().split("\n").filter(Boolean);
      expect(lines).toHaveLength(1);
      expect(lines[0]).toContain(token);
    }

    const valid = runCli(["--shard-count", "8", "--shard-index", "0"]);
    expect(valid.exitCode).toBe(0);
    expect(valid.stdout.toString("utf8").trim().length).toBeGreaterThan(0);
  });
});

describe("parts of a split E2E file", () => {
  test("parsePart reads <part>/<parts> and rejects every other form, also numbers too big to read exactly", () => {
    expect(parsePart(undefined)).toBeUndefined();
    expect(parsePart("")).toBeUndefined();
    expect(parsePart("1/1")).toEqual({ part: 1, parts: 1 });
    expect(parsePart("2/3")).toEqual({ part: 2, parts: 3 });
    const max = Number.MAX_SAFE_INTEGER;
    expect(parsePart(`${max}/${max}`)).toEqual({ part: max, parts: max });

    const malformed = [
      "0/2", "3/2", "1/0", "1", "2/", "/2", "a/b", "1/2/3", " 1/2", "1/2 ", "1/2\n", "01/2", "1/02",
      "-1/2", "+1/2", "1.0/2", "1e1/20", "１/２",
      // 9007199254740993 reads as 9007199254740992, and 310 nines read as Infinity.
      "9007199254740993/9007199254740993", "1/9007199254740993", `${"9".repeat(310)}/${"9".repeat(310)}`,
    ];
    const accepted = malformed.filter((raw) => {
      try {
        parsePart(raw);
        return true;
      } catch (error) {
        return !String(error).includes("FX_E2E_PART must be <part>/<parts>");
      }
    });
    expect(accepted).toEqual([]);
  });

  // Runs a copy of ci-run-files.sh in a new folder, with probe.test.ts beside
  // it. Each run of the probe records the FX_E2E_PART it got. A run fails when
  // its FX_E2E_PART is FAIL_ALWAYS, or is FAIL_ONCE on its first run.
  function runFiles(args: string[], env: { FX_E2E_PART?: string; FAIL_ONCE?: string; FAIL_ALWAYS?: string }) {
    const root = mkdtempSync(join(tmpdir(), "fx-ci-run-files-"));
    try {
      const seenPath = join(root, "seen.jsonl");
      const failedOnce = join(root, "failed-once");
      copyFileSync(join(import.meta.dir, "ci-run-files.sh"), join(root, "ci-run-files.sh"));
      // ci-run-files.sh reads which tests failed with this helper beside it.
      copyFileSync(join(import.meta.dir, "ci-retry-filter.ts"), join(root, "ci-retry-filter.ts"));
      writeFileSync(
        join(root, "probe.test.ts"),
        [
          `import { appendFileSync, existsSync, writeFileSync } from "node:fs";`,
          `import { test } from "bun:test";`,
          `const part = process.env.FX_E2E_PART ?? null;`,
          `appendFileSync(${JSON.stringify(seenPath)}, JSON.stringify(part) + "\\n");`,
          `test("probe", () => {`,
          `  if (part !== null && part === process.env.FAIL_ALWAYS) throw new Error("fails every run");`,
          `  if (part !== null && part === process.env.FAIL_ONCE && !existsSync(${JSON.stringify(failedOnce)})) {`,
          `    writeFileSync(${JSON.stringify(failedOnce)}, "");`,
          `    throw new Error("fails its first run");`,
          `  }`,
          `});`,
        ].join("\n"),
      );
      const childEnv: Record<string, string | undefined> = {
        ...process.env,
        PATH: `${dirname(process.execPath)}:${process.env.PATH ?? ""}`,
        // ci-run-files.sh keeps its tmux servers under RUNNER_TEMP.
        RUNNER_TEMP: root,
        FX_E2E_PART: env.FX_E2E_PART,
        FAIL_ONCE: env.FAIL_ONCE,
        FAIL_ALWAYS: env.FAIL_ALWAYS,
      };
      for (const key of Object.keys(childEnv)) if (childEnv[key] === undefined) delete childEnv[key];
      const result = Bun.spawnSync({
        cmd: ["bash", join(root, "ci-run-files.sh"), ...args],
        cwd: root,
        env: childEnv,
        stdout: "pipe",
        stderr: "pipe",
      });
      const seen = existsSync(seenPath)
        ? readFileSync(seenPath, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line) as string | null)
        : [];
      return {
        exitCode: result.exitCode,
        stdout: result.stdout.toString("utf8"),
        stderr: result.stderr.toString("utf8"),
        seen,
      };
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  test("ci-run-files.sh runs a <file>#<part>/<parts> argument with FX_E2E_PART set, and a whole file without it", () => {
    const run = runFiles(["probe.test.ts#1/2", "probe.test.ts#2/2", "probe.test.ts"], { FX_E2E_PART: "9/9" });
    expect(run.exitCode).toBe(0);
    expect(run.seen).toEqual(["1/2", "2/2", null]);
  }, 60_000);

  test("ci-run-files.sh retries only the part that failed, and fails when its retry fails too", () => {
    const flaky = runFiles(["probe.test.ts#1/2", "probe.test.ts#2/2", "probe.test.ts"], { FAIL_ONCE: "1/2" });
    expect(flaky.exitCode).toBe(0);
    expect(flaky.seen).toEqual(["1/2", "1/2", "2/2", null]);
    expect(flaky.stdout).toContain("Retrying 1 failed E2E test(s) after resetting tmux: probe.test.ts#1/2\n");
    expect(flaky.stdout).toContain("::warning title=E2E passed only on retry::probe.test.ts#1/2 failed and then passed on retry.");

    const broken = runFiles(["probe.test.ts#1/2", "probe.test.ts#2/2", "probe.test.ts"], { FAIL_ALWAYS: "2/2" });
    expect(broken.exitCode).toBe(1);
    expect(broken.seen).toEqual(["1/2", "2/2", "2/2", null]);
  }, 60_000);

  // ci-run-files.sh refuses a part before any file runs exactly when
  // e2e-part.ts would refuse it, so no file runs ahead of a part that cannot.
  test("ci-run-files.sh refuses, before it runs any file, each part that parsePart refuses, and runs each part it takes", () => {
    const max = Number.MAX_SAFE_INTEGER;
    const parts = [
      "1/1", "2/2", "1/3", `${max}/${max}`,
      "", "2", "a/b", "0/2", "1/0", "1/2/3", "01/2", "3/2",
      // 9007199254740992 is past the largest safe integer, and 20 digits are
      // past what bash's 64-bit arithmetic holds: it reads
      // 18446744073709551617, 2^64 + 1, as 1.
      "9007199254740992/9007199254740992", "1/9007199254740992",
      "1/99999999999999999999", "99999999999999999999/99999999999999999999", "1/18446744073709551617",
    ];
    const takes = (part: string) => {
      if (part === "") return false;
      try {
        parsePart(part);
        return true;
      } catch {
        return false;
      }
    };
    for (const part of parts) {
      const unit = `probe.test.ts#${part}`;
      const run = runFiles(["probe.test.ts", unit], {});
      if (takes(part)) {
        expect({ unit, exitCode: run.exitCode, seen: run.seen }).toEqual({ unit, exitCode: 0, seen: [null, part] });
      } else {
        expect({ unit, exitCode: run.exitCode, seen: run.seen }).toEqual({ unit, exitCode: 2, seen: [] });
        expect(run.stderr).toContain(`<test-file>#<part>/<parts>, such as 1/2: ${unit}`);
      }
    }
    const noFile = runFiles(["probe.test.ts", "#1/2"], {});
    expect({ exitCode: noFile.exitCode, seen: noFile.seen }).toEqual({ exitCode: 2, seen: [] });
    expect(noFile.stderr).toContain("<test-file>#<part>/<parts>, such as 1/2: #1/2");
  }, 120_000);
});

// TmuxSession removes the names in DEFAULT_UNSET_ENV_KEYS itself, and it
// writes each variable it is given into the pane's launch script, so a whole
// environment from fxChildEnv(...) would only copy every variable of the
// developer's or the runner's shell into that file (tests/AGENTS.md).
describe("TmuxSession environments", () => {
  test("the scan finds a whole environment given to TmuxSession in each way the tests build one", () => {
    const whole = {
      inline: `await TmuxSession.create({ cmd, env: fxChildEnv({ HOME: home }) });`,
      variable: `const env = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ cmd, env });`,
      spread: `const base = fxChildEnv();\nawait TmuxSession.create({ env: { ...base, FX_SOUND: "0" } });`,
      assign: `const env = {};\nObject.assign(env, fxChildEnv());\nawait TmuxSession.create({ env });`,
      helper: `const gatewayEnv = (home: string) => fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env: gatewayEnv(home) });`,
      aliasedImport: `import { fxChildEnv as childEnv } from "../evals/eval-helpers";\nawait TmuxSession.create({ env: childEnv({ HOME: home }) });`,
      aliasedVariable: `import { FX_BIN, fxChildEnv as childEnv } from "../evals/eval-helpers";\nconst env = childEnv();\nawait TmuxSession.create({ env });`,
      destructuredAlias: `const { fxChildEnv: makeEnv } = await import("../evals/eval-helpers");\nawait TmuxSession.create({ env: makeEnv() });`,
      namespace: `import * as helpers from "../evals/eval-helpers";\nawait TmuxSession.create({ env: helpers.fxChildEnv() });`,
      assignedAlias: `const makeEnv = fxChildEnv;\nawait TmuxSession.create({ env: makeEnv({ HOME: home }) });`,
      assignedAliasTyped: `const makeEnv: typeof fxChildEnv = fxChildEnv;\nawait TmuxSession.create({ env: makeEnv({ HOME: home }) });`,
      dollarPrefixVar: `const $env = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env: $env });`,
      dollarSuffixVar: `const env$ = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env: env$ });`,
      dollarFn: `const $make = () => fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env: $make() });`,
      dollarDestructure: `function fix() { return { env: fxChildEnv() }; }\nconst { env: $e } = fix();\nawait TmuxSession.create({ env: $e });`,
      dollarCopyLoop: [
        `const $env: Record<string, string> = {};`,
        `for (const [$k, v] of Object.entries(fxChildEnv())) if (v !== undefined) $env[$k] = v;`,
        `await TmuxSession.create({ env: $env });`,
      ].join("\n"),
      uninitLetThenAssign: `let env: Record<string, string | undefined>;\nenv = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      uninitLetSimple: `let env;\nenv = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      returnRegexBacktick: "function isTick() { return /`/; }\nawait TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      returnRegexQuote: "function isQuote() { return /'/; } await TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      objectAssignFreshTarget: `const base = fxChildEnv({ HOME: home });\nconst env = Object.assign({ FX_SOUND: "0" }, base);\nawait TmuxSession.create({ env });`,
      templateCommentBrace: "const s = `${/* } */ x}`;\nawait TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      secondDeclaratorInit: `let base = 1, env = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      secondDeclaratorLater: `let other = 1, env;\nenv = fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      secondDeclaratorTyped: `const base: Record<string, string> = {}, env: Record<string, string | undefined> = fxChildEnv();\nawait TmuxSession.create({ env });`,
      nullishAssign: `let env: Record<string, string | undefined> | undefined;\nenv ??= fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      orAssign: `let env: Record<string, string | undefined> | undefined;\nenv ||= fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      andAssign: `let env: Record<string, string | undefined> = { HOME: home };\nenv &&= fxChildEnv({ HOME: home });\nawait TmuxSession.create({ env });`,
      awaitRegex: "async function tick() { return await /`/; }\nawait TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      arrowRegex: "const hasTick = (s: string) => /`/.test(s);\nawait TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      ifRegex: "if (ok) /'/.test(s); await TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      whileRegex: "while (more()) /`/.test(next());\nawait TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      forRegex: "for (const s of list) /`/.test(s);\nawait TmuxSession.create({ env: fxChildEnv({ HOME: home }) });",
      // A `/` after a call's `)` is a division. Read as a regex, it would
      // run to the comment's `/` and hide the call.
      divisionAfterCall: "const r = size(a) / 2; await TmuxSession.create({ env: fxChildEnv({ HOME: home }) }); // /",
      copiedInFixture: [
        `function fixture() {`,
        `  const env: Record<string, string> = {};`,
        `  for (const [key, value] of Object.entries(fxChildEnv())) if (value !== undefined) env[key] = value;`,
        `  return { home, env };`,
        `}`,
        `const f = fixture();`,
        `await TmuxSession.create({ env: f.env });`,
      ].join("\n"),
    };
    const own = {
      literal: `await TmuxSession.create({ env: { HOME: home, PATH: process.env.PATH ?? "" } });`,
      otherProcess: `const env = fxChildEnv({ HOME: home });\nBun.spawn([bin], { env });\nawait TmuxSession.create({ env: { HOME: home } });`,
      otherFunction: [
        `function ask() { const env = fxChildEnv(); return Bun.spawn([bin], { env }); }`,
        `function tui() { const env = { HOME: home }; return TmuxSession.create({ env }); }`,
      ].join("\n"),
      inString: `await TmuxSession.create({ env: { NOTE: "fxChildEnv({}) is text here" } });`,
      otherMember: [
        `function fixture() {`,
        `  const env = fxChildEnv();`,
        `  return { home: "/tmp/home", env };`,
        `}`,
        `const f = fixture();`,
        `await TmuxSession.create({ env: { HOME: f.home } });`,
      ].join("\n"),
      aliasOfOther: `import { fxChildEnv as makeEnv, localEnv as childEnv } from "./envs";\nawait TmuxSession.create({ env: childEnv() });`,
      // Without semicolons: `let env` has no initializer, and the next
      // line's `=` belongs to `other`.
      asiLetFalsePositive: `let env\nconst other = fxChildEnv({ HOME: home })\nenv = { HOME: home }\nawait TmuxSession.create({ env })`,
      dollarNameOwn: `const $env = { HOME: home };\nconst env = fxChildEnv();\nawait TmuxSession.create({ env: $env });`,
      secondDeclaratorOwn: `let env = { HOME: home }, other = fxChildEnv();\nawait TmuxSession.create({ env });`,
    };
    const scan = (cases: Record<string, string>) =>
      Object.fromEntries(Object.entries(cases).map(([name, source]) => [name, wholeEnvTmuxLines(source)]));
    expect(scan(whole)).toEqual({
      inline: [1], variable: [2], spread: [2], assign: [3], helper: [2],
      aliasedImport: [2], aliasedVariable: [3], destructuredAlias: [2], namespace: [2],
      assignedAlias: [2], assignedAliasTyped: [2],
      dollarPrefixVar: [2], dollarSuffixVar: [2], dollarFn: [2], dollarDestructure: [3], dollarCopyLoop: [3],
      uninitLetThenAssign: [3], uninitLetSimple: [3],
      returnRegexBacktick: [2], returnRegexQuote: [1],
      objectAssignFreshTarget: [3], templateCommentBrace: [2],
      secondDeclaratorInit: [2], secondDeclaratorLater: [3], secondDeclaratorTyped: [2],
      nullishAssign: [3], orAssign: [3], andAssign: [3],
      awaitRegex: [2], arrowRegex: [2], ifRegex: [1], whileRegex: [2], forRegex: [2], divisionAfterCall: [1],
      copiedInFixture: [7],
    });
    expect(scan(own)).toEqual({
      literal: [], otherProcess: [], otherFunction: [], inString: [], otherMember: [], aliasOfOther: [],
      asiLetFalsePositive: [], dollarNameOwn: [], secondDeclaratorOwn: [],
    });
  });

  test("no TmuxSession under tests/e2e or tests/tla gets the whole environment that fxChildEnv builds", () => {
    const repo = join(import.meta.dir, "..", "..");
    // TmuxSession's own tests give it a whole environment on purpose, to check its launch script.
    const ownTests = new Set(["tests/e2e/tmux-helpers.test.ts"]);
    const sources: string[] = [];
    const walk = (dir: string) => {
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        if (entry.name === "node_modules" || entry.name.startsWith(".")) continue;
        const path = join(dir, entry.name);
        if (entry.isDirectory()) walk(path);
        else if (/\.(ts|mjs)$/.test(entry.name)) sources.push(path);
      }
    };
    walk(join(repo, "tests", "e2e"));
    walk(join(repo, "tests", "tla"));

    let calls = 0;
    const found: string[] = [];
    for (const path of sources) {
      const file = relative(repo, path);
      const source = readFileSync(path, "utf8");
      if (ownTests.has(file) || !source.includes("TmuxSession.create")) continue;
      calls += source.match(/TmuxSession\.create\s*\(/g)?.length ?? 0;
      for (const line of wholeEnvTmuxLines(source)) found.push(`${file}:${line}`);
    }
    expect(calls).toBeGreaterThan(100);
    expect(found).toEqual([]);
  });
});

// A test that launches fx builds its environment with fxChildEnv, so the
// names that DEFAULT_UNSET_ENV_KEYS lists, such as the credentials, FX_HOME
// and FX_TEST_*, never reach fx from the shell that runs the tests
// (tests/AGENTS.md).
describe("fx launch environments", () => {
  test("the scan finds a launch of fx in a function that builds an environment from process.env", () => {
    const found = {
      spread: `function run() {\n  const env = { ...process.env, HOME: home };\n  return spawn(FX_BIN, ["ask"], { env });\n}`,
      copyLoop: [
        `function start(root: Root): ChildProcess {`,
        `  const env: Record<string, string> = {};`,
        `  for (const [key, value] of Object.entries({ ...process.env, ...root.env })) if (value !== undefined) env[key] = value;`,
        `  if (quiet) {`,
        `    return nodeSpawn(FX_BIN, args, { env });`,
        `  }`,
        `  return nodeSpawn(FX_BIN, args, { env });`,
        `}`,
      ].join("\n"),
      whole: `const proc = Bun.spawn([FX_BIN, "acp"], { env: process.env });`,
      assign: `function run() {\n  const env = Object.assign({}, process.env);\n  return spawnSync(FX_BIN, [], { env });\n}`,
      alias: `const fx = FX_BIN;\nconst run = () => {\n  const env = { ...process.env };\n  return execFileSync(fx, ["--version"], { env });\n};`,
      bracedReturnType: [
        `async function acp(): Promise<{ ids: string[]; done: boolean }> {`,
        `  const env = { ...process.env };`,
        `  const proc = spawn(FX_BIN, ["acp"], { env });`,
        `  return { ids: [], done: true };`,
        `}`,
      ].join("\n"),
    };
    const clean = {
      builder: `function run() {\n  const env = fxChildEnv({ HOME: home });\n  return spawn(FX_BIN, ["ask"], { env });\n}`,
      readsOneName: `function run() {\n  const env = fxChildEnv({ PATH: process.env.PATH ?? "" });\n  return nodeSpawn(FX_BIN, [], { env });\n}`,
      otherFunction: `function git() { return spawnSync("git", ["status"], { env: { ...process.env, GIT_DIR: dir } }); }\nfunction ask() { return spawn(FX_BIN, ["ask"], { env: fxChildEnv() }); }`,
      otherProgram: `function run() {\n  const env = { ...process.env, HOME: home };\n  return spawn("tmux", ["new-session"], { env });\n}`,
      inText: `function run() {\n  // { ...process.env } would keep the credentials\n  const note = "{ ...process.env }";\n  return spawn(FX_BIN, [], { env: fxChildEnv() });\n}`,
      inIfBlock: `function run() {\n  if (ready) {\n    const env = fxChildEnv();\n    return spawn(FX_BIN, [], { env });\n  }\n}\nconst other = { ...process.env };`,
    };
    const scan = (cases: Record<string, string>) =>
      Object.fromEntries(Object.entries(cases).map(([name, source]) => [name, processEnvFxLaunchLines(source)]));
    expect(scan(found)).toEqual({ spread: [3], copyLoop: [5, 7], whole: [1], assign: [3], alias: [4], bracedReturnType: [3] });
    expect(scan(clean)).toEqual({ builder: [], readsOneName: [], otherFunction: [], otherProgram: [], inText: [], inIfBlock: [] });
  });

  test("no test under tests/ launches fx with an environment built from process.env", () => {
    const repo = join(import.meta.dir, "..", "..");
    // Launches that take process.env on purpose, with how many each file has.
    const allowed = new Map([
      // runFx is the one launcher for evals and live tests: it keeps the
      // developer's credentials on purpose, and fxChildEnv builds the rest.
      ["tests/evals/eval-helpers.ts", 1],
    ]);
    const sources: string[] = [];
    const walk = (dir: string) => {
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        if (entry.name === "node_modules" || entry.name.startsWith(".")) continue;
        const path = join(dir, entry.name);
        if (entry.isDirectory()) walk(path);
        else if (/\.(ts|mjs)$/.test(entry.name)) sources.push(path);
      }
    };
    for (const dir of ["e2e", "evals", "tla"]) walk(join(repo, "tests", dir));

    let launchers = 0;
    const found: string[] = [];
    for (const path of sources) {
      const file = relative(repo, path);
      const source = readFileSync(path, "utf8");
      if (!source.includes("FX_BIN")) continue;
      launchers += 1;
      const lines = processEnvFxLaunchLines(source);
      if (lines.length === (allowed.get(file) ?? 0)) continue;
      for (const line of lines) found.push(`${file}:${line}`);
    }
    expect(launchers).toBeGreaterThan(50);
    expect(found).toEqual([]);
  });
});

describe("CI E2E file runner (ci-run-files.sh)", () => {
  const runnerSource = join(import.meta.dir, "ci-run-files.sh");
  const helperSource = join(import.meta.dir, "ci-retry-filter.ts");

  function withFixtureDir(fn: (dir: string, runScript: (files: string[]) => ReturnType<typeof Bun.spawnSync>) => void) {
    const dir = mkdtempSync(join(tmpdir(), "fx-ci-run-files-"));
    const tmuxTemp = join(dir, "tmp");
    const scriptPath = join(dir, "ci-run-files.sh");
    copyFileSync(runnerSource, scriptPath);
    copyFileSync(helperSource, join(dir, "ci-retry-filter.ts"));
    chmodSync(scriptPath, 0o755);
    const runScript = (files: string[]) =>
      Bun.spawnSync(["bash", scriptPath, ...files], {
        cwd: dir,
        env: { ...process.env, RUNNER_TEMP: tmuxTemp, FX_SOUND: "0" },
        stdout: "pipe",
        stderr: "pipe",
      });
    try {
      fn(dir, runScript);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }

  test("retries only the failed test and warns when it passes on retry", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "failed-once");
      writeFileSync(
        join(dir, "flaky.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
test("passing sibling", () => {
  appendFileSync(log, "passing sibling\\n");
  expect(1).toBe(1);
});
test("flaky target", () => {
  appendFileSync(log, "flaky target\\n");
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    expect(1).toBe(2);
  }
  expect(1).toBe(1);
});
test("flaky target suffix", () => {
  appendFileSync(log, "flaky target suffix\\n");
  expect(1).toBe(1);
});
`,
      );

      const res = runScript(["flaky.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain(
        "::warning title=E2E passed only on retry::flaky.test.ts failed and then passed on retry.",
      );
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual([
        "passing sibling",
        "flaky target",
        "flaky target suffix",
        "flaky target",
      ]);
    });
  });

  test("fails the job when a retried test fails a second time", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      writeFileSync(
        join(dir, "always-fail.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
test("passing sibling", () => {
  appendFileSync(log, "passing sibling\\n");
  expect(1).toBe(1);
});
test("always fails", () => {
  appendFileSync(log, "always fails\\n");
  expect(1).toBe(2);
});
`,
      );

      const res = runScript(["always-fail.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).not.toBe(0);
      expect(out).not.toContain("::warning title=E2E passed only on retry::");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["passing sibling", "always fails", "always fails"]);
    });
  });

  test("retries exact tests with regex metacharacters, backslashes, and nested describe prefixes", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerA = join(dir, "marker-a");
      const markerB = join(dir, "marker-b");
      writeFileSync(
        join(dir, "special.test.ts"),
        `import { describe, test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const markerA = ${JSON.stringify(markerA)};
const markerB = ${JSON.stringify(markerB)};
test("unrelated sibling", () => {
  appendFileSync(log, "unrelated\\n");
  expect(1).toBe(1);
});
test("special ()[]*.+?|$^\\\\{1,2} a > b", () => {
  appendFileSync(log, "special\\n");
  if (!existsSync(markerA)) {
    writeFileSync(markerA, "1");
    expect(1).toBe(2);
  }
});
describe("outer (grp)", () => {
  describe("inner [1]", () => {
    test("nested > flaky", () => {
      appendFileSync(log, "nested\\n");
      if (!existsSync(markerB)) {
        writeFileSync(markerB, "1");
        expect(1).toBe(2);
      }
    });
    test("nested > flaky extra", () => {
      appendFileSync(log, "nested-extra\\n");
      expect(1).toBe(1);
    });
  });
});
`,
      );

      const res = runScript(["special.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("::warning title=E2E passed only on retry::special.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual([
        "unrelated",
        "special",
        "nested",
        "nested-extra",
        "special",
        "nested",
      ]);
    });
  });

  test("falls back to whole-file retry when the test process crashes before reporting failures", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "crashed-once");
      writeFileSync(
        join(dir, "crash.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
test("first test", () => {
  appendFileSync(log, "first\\n");
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    process.exit(1);
  }
  expect(1).toBe(1);
});
test("second test", () => {
  appendFileSync(log, "second\\n");
  expect(1).toBe(1);
});
`,
      );

      const res = runScript(["crash.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying failed E2E file after resetting tmux: crash.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::crash.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["first", "first", "second"]);
    });
  });

  test("falls back to whole-file retry when a lifecycle hook fails", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "hook-failed-once");
      writeFileSync(
        join(dir, "hook.test.ts"),
        `import { beforeAll, describe, test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
describe("suite with hook", () => {
  beforeAll(() => {
    if (!existsSync(marker)) {
      writeFileSync(marker, "1");
      throw new Error("boom in beforeAll");
    }
  });
  test("inside suite", () => {
    appendFileSync(log, "inside\\n");
    expect(1).toBe(1);
  });
});
`,
      );

      const res = runScript(["hook.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying failed E2E file after resetting tmux: hook.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::hook.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["inside"]);
    });
  });

  test("falls back to whole-file retry when more than 20 tests fail", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "many-failed-once");
      writeFileSync(
        join(dir, "many.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
const firstRun = !existsSync(marker);
if (firstRun) writeFileSync(marker, "1");
test("passing sentinel", () => {
  appendFileSync(log, "sentinel\\n");
  expect(1).toBe(1);
});
for (let i = 1; i <= 21; i += 1) {
  test(\`flaky #\${i}\`, () => {
    expect(firstRun ? 1 : 2).toBe(2);
  });
}
`,
      );

      const res = runScript(["many.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying failed E2E file after resetting tmux: many.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::many.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["sentinel", "sentinel"]);
    });
  });

  test("preserves leading/trailing whitespace and parses FORCE_COLOR output", () => {
    withFixtureDir((dir) => {
      const logPath = join(dir, "runs.log");
      const markerA = join(dir, "ws-a");
      const markerB = join(dir, "ws-b");
      const scriptPath = join(dir, "ci-run-files.sh");
      writeFileSync(
        join(dir, "ws.test.ts"),
        `import { describe, test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const markerA = ${JSON.stringify(markerA)};
const markerB = ${JSON.stringify(markerB)};
test("passing sibling", () => {
  appendFileSync(log, "sibling\\n");
  expect(1).toBe(1);
});
test("  padded name\\t", () => {
  appendFileSync(log, "padded\\n");
  if (!existsSync(markerA)) {
    writeFileSync(markerA, "1");
    expect(1).toBe(2);
  }
});
describe(" outer ", () => {
  test("inner ", () => {
    appendFileSync(log, "nested-ws\\n");
    if (!existsSync(markerB)) {
      writeFileSync(markerB, "1");
      expect(1).toBe(2);
    }
  });
});
`,
      );

      const res = Bun.spawnSync(["bash", scriptPath, "ws.test.ts"], {
        cwd: dir,
        env: { ...process.env, RUNNER_TEMP: join(dir, "tmp"), FX_SOUND: "0", FORCE_COLOR: "1" },
        stdout: "pipe",
        stderr: "pipe",
      });
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying 2 failed E2E test(s) after resetting tmux: ws.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::ws.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["sibling", "padded", "nested-ws", "padded", "nested-ws"]);
    });
  });

  test("uses targeted retry on large files where Bun prints a trailing failed-tests recap", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "recap-flaky");
      writeFileSync(
        join(dir, "recap.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
for (let i = 1; i <= 25; i += 1) {
  test(\`passing #\${i}\`, () => {
    appendFileSync(log, \`pass-\${i}\\n\`);
    expect(1).toBe(1);
  });
}
test("single flaky in large file", () => {
  appendFileSync(log, "flaky\\n");
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    expect(1).toBe(2);
  }
});
`,
      );

      const res = runScript(["recap.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("1 tests failed:");
      expect(out).toContain("Retrying 1 failed E2E test(s) after resetting tmux: recap.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::recap.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r.startsWith("pass-"))).toHaveLength(25);
      expect(runs.filter((r) => r === "flaky")).toHaveLength(2);
    });
  });

  test("uses targeted retry when fast failures omit the duration bracket", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "fast-flaky");
      writeFileSync(
        join(dir, "fast.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
const firstRun = !existsSync(marker);
if (firstRun) writeFileSync(marker, "1");
test("passing sibling", () => {
  appendFileSync(log, "sibling\\n");
  expect(1).toBe(1);
});
for (let i = 1; i <= 15; i += 1) {
  test(\`instant \${i}\`, () => {
    appendFileSync(log, \`instant-\${i}\\n\`);
    if (firstRun) throw new Error("boom");
  });
}
`,
      );

      const res = runScript(["fast.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying 15 failed E2E test(s) after resetting tmux: fast.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::fast.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r === "sibling")).toHaveLength(1);
      expect(runs.filter((r) => r.startsWith("instant-"))).toHaveLength(30);
    });
  });

  test("keeps targeted retry when a timed-out test precedes another failure in the recap", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerA = join(dir, "timeout-once");
      const markerB = join(dir, "second-fail-once");
      writeFileSync(
        join(dir, "recap-timeout.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const markerA = ${JSON.stringify(markerA)};
const markerB = ${JSON.stringify(markerB)};
for (let i = 1; i <= 25; i += 1) {
  test(\`passing #\${i}\`, () => {
    appendFileSync(log, \`pass-\${i}\\n\`);
    expect(1).toBe(1);
  });
}
test("timeout first", async () => {
  appendFileSync(log, "timeout-first\\n");
  if (!existsSync(markerA)) {
    writeFileSync(markerA, "1");
    await new Promise(() => {});
  }
  expect(1).toBe(1);
}, 30);
test("expect second", () => {
  appendFileSync(log, "expect-second\\n");
  if (!existsSync(markerB)) {
    writeFileSync(markerB, "1");
    expect(1).toBe(2);
  }
});
`,
      );

      const res = runScript(["recap-timeout.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("2 tests failed:");
      expect(out).toContain("Retrying 2 failed E2E test(s) after resetting tmux: recap-timeout.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::recap-timeout.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r.startsWith("pass-"))).toHaveLength(25);
      expect(runs.filter((r) => r === "timeout-first")).toHaveLength(2);
      expect(runs.filter((r) => r === "expect-second")).toHaveLength(2);
    });
  });

  test("falls back to whole-file retry when targeted retry runs fewer tests than failed (no false green)", () => {
    withFixtureDir((dir) => {
      const logPath = join(dir, "runs.log");
      const markerOne = join(dir, "flaky-one");
      const scriptPath = join(dir, "ci-run-files.sh");
      const shimDir = join(dir, "bin");
      const shimPath = join(shimDir, "bun");
      const realBun = process.execPath;

      mkdirSync(shimDir, { recursive: true });
      writeFileSync(
        shimPath,
        `#!/usr/bin/env bash
args=()
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-t" ] && [ "$#" -ge 2 ]; then
    args+=("-t" "^flaky one$")
    shift 2
  else
    args+=("$1")
    shift
  fi
done
exec ${JSON.stringify(realBun)} "\${args[@]}"
`,
      );
      chmodSync(shimPath, 0o755);

      writeFileSync(
        join(dir, "partial-fail.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerOne)};
test("flaky one", () => {
  appendFileSync(log, "flaky-one\\n");
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    expect(1).toBe(2);
  }
});
test("always fails two", () => {
  appendFileSync(log, "always-fails-two\\n");
  expect(1).toBe(2);
});
`,
      );

      const res = Bun.spawnSync(["bash", scriptPath, "partial-fail.test.ts"], {
        cwd: dir,
        env: {
          ...process.env,
          PATH: `${shimDir}:${process.env.PATH ?? ""}`,
          RUNNER_TEMP: join(dir, "tmp"),
          FX_SOUND: "0",
        },
        stdout: "pipe",
        stderr: "pipe",
      });
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).not.toBe(0);
      expect(out).toContain("falling back to whole-file retry: partial-fail.test.ts");
      expect(out).not.toContain("::warning title=E2E passed only on retry::");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r === "always-fails-two")).toHaveLength(2);
    });
  });

  test("falls back to whole-file retry on partial match and warns when the whole file then passes", () => {
    withFixtureDir((dir) => {
      const logPath = join(dir, "runs.log");
      const markerOne = join(dir, "flaky-one");
      const markerTwo = join(dir, "flaky-two");
      const scriptPath = join(dir, "ci-run-files.sh");
      const shimDir = join(dir, "bin");
      const shimPath = join(shimDir, "bun");
      const realBun = process.execPath;

      mkdirSync(shimDir, { recursive: true });
      writeFileSync(
        shimPath,
        `#!/usr/bin/env bash
args=()
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-t" ] && [ "$#" -ge 2 ]; then
    args+=("-t" "^flaky one$")
    shift 2
  else
    args+=("$1")
    shift
  fi
done
exec ${JSON.stringify(realBun)} "\${args[@]}"
`,
      );
      chmodSync(shimPath, 0o755);

      writeFileSync(
        join(dir, "partial-pass.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const markerOne = ${JSON.stringify(markerOne)};
const markerTwo = ${JSON.stringify(markerTwo)};
test("flaky one", () => {
  appendFileSync(log, "flaky-one\\n");
  if (!existsSync(markerOne)) {
    writeFileSync(markerOne, "1");
    expect(1).toBe(2);
  }
});
test("flaky two", () => {
  appendFileSync(log, "flaky-two\\n");
  if (!existsSync(markerTwo)) {
    writeFileSync(markerTwo, "1");
    expect(1).toBe(2);
  }
});
`,
      );

      const res = Bun.spawnSync(["bash", scriptPath, "partial-pass.test.ts"], {
        cwd: dir,
        env: {
          ...process.env,
          PATH: `${shimDir}:${process.env.PATH ?? ""}`,
          RUNNER_TEMP: join(dir, "tmp"),
          FX_SOUND: "0",
        },
        stdout: "pipe",
        stderr: "pipe",
      });
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("falling back to whole-file retry: partial-pass.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::partial-pass.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r === "flaky-two")).toHaveLength(2);
    });
  });

  test("falls back when an extra colliding name masks an unretried failure under stock Bun", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerA = join(dir, "collide-a");
      writeFileSync(
        join(dir, "collide.test.ts"),
        `import { describe, test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const markerA = ${JSON.stringify(markerA)};
test("a b", () => {
  appendFileSync(log, "flat-ab\\n");
  expect(1).toBe(1);
});
describe("a", () => {
  test("b", () => {
    appendFileSync(log, "nested-ab\\n");
    if (!existsSync(markerA)) {
      writeFileSync(markerA, "1");
      expect(1).toBe(2);
    }
  });
});
describe("", () => {
  test("always fails empty describe", () => {
    appendFileSync(log, "empty-describe\\n");
    expect(1).toBe(2);
  });
});
`,
      );

      const res = runScript(["collide.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).not.toBe(0);
      expect(out).toContain("falling back to whole-file retry: collide.test.ts");
      expect(out).not.toContain("::warning title=E2E passed only on retry::");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r === "empty-describe")).toHaveLength(2);
    });
  });

  test("falls back when a same-name passing test masks an unretried failing test under stock Bun", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      writeFileSync(
        join(dir, "same-name-mask.test.ts"),
        `import { describe, test, expect } from "bun:test";
import { appendFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
test("inner", () => {
  appendFileSync(log, "top-inner-pass\\n");
  expect(1).toBe(1);
});
describe("", () => {
  test("inner", () => {
    appendFileSync(log, "empty-desc-inner-fail\\n");
    expect(1).toBe(2);
  });
});
`,
      );

      const res = runScript(["same-name-mask.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).not.toBe(0);
      expect(out).toContain("falling back to whole-file retry: same-name-mask.test.ts");
      expect(out).not.toContain("::warning title=E2E passed only on retry::");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r === "empty-desc-inner-fail")).toHaveLength(2);
    });
  });

  test("preserves FX_E2E_PART during targeted retry for file#part/parts units", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "part-flaky");
      writeFileSync(
        join(dir, "parted.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
test("part sibling", () => {
  appendFileSync(log, \`sibling:\${process.env.FX_E2E_PART ?? ""}\\n\`);
  expect(process.env.FX_E2E_PART).toBe("1/2");
});
test("part flaky", () => {
  appendFileSync(log, \`flaky:\${process.env.FX_E2E_PART ?? ""}\\n\`);
  expect(process.env.FX_E2E_PART).toBe("1/2");
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    expect(1).toBe(2);
  }
});
`,
      );

      const res = runScript(["parted.test.ts#1/2"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying 1 failed E2E test(s) after resetting tmux: parted.test.ts#1/2");
      expect(out).toContain("::warning title=E2E passed only on retry::parted.test.ts#1/2");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["sibling:1/2", "flaky:1/2", "flaky:1/2"]);
    });
  });

  test("falls back to whole-file retry when targeted retry matches 0 tests", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "zero-match-once");
      writeFileSync(
        join(dir, "zero-flaky.test.ts"),
        `import { describe, test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
test("passing sibling", () => {
  appendFileSync(log, "sibling\\n");
  expect(1).toBe(1);
});
describe("", () => {
  test("empty describe flaky", () => {
    appendFileSync(log, "empty-flaky\\n");
    if (!existsSync(marker)) {
      writeFileSync(marker, "1");
      expect(1).toBe(2);
    }
  });
});
`,
      );

      const passRes = runScript(["zero-flaky.test.ts"]);
      const passOut = passRes.stdout.toString("utf8") + passRes.stderr.toString("utf8");
      expect(passRes.exitCode).toBe(0);
      expect(passOut).toContain("Targeted E2E retry matched 0 tests; falling back to whole-file retry: zero-flaky.test.ts");
      expect(passOut).toContain("::warning title=E2E passed only on retry::zero-flaky.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["sibling", "empty-flaky", "sibling", "empty-flaky"]);

      writeFileSync(
        join(dir, "zero-fail.test.ts"),
        `import { describe, test, expect } from "bun:test";
describe("", () => {
  test("empty describe always fails", () => {
    expect(1).toBe(2);
  });
});
`,
      );
      const failRes = runScript(["zero-fail.test.ts"]);
      const failOut = failRes.stdout.toString("utf8") + failRes.stderr.toString("utf8");
      expect(failRes.exitCode).not.toBe(0);
      expect(failOut).toContain("Targeted E2E retry matched 0 tests; falling back to whole-file retry: zero-fail.test.ts");
      expect(failOut).not.toContain("::warning title=E2E passed only on retry::");
    });
  });

  test("uses targeted retry at the exact 20-failure cap", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "twenty-failed-once");
      writeFileSync(
        join(dir, "twenty.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
const firstRun = !existsSync(marker);
if (firstRun) writeFileSync(marker, "1");
test("passing sentinel", () => {
  appendFileSync(log, "sentinel\\n");
  expect(1).toBe(1);
});
for (let i = 1; i <= 20; i += 1) {
  test(\`flaky #\${i}\`, () => {
    appendFileSync(log, \`flaky-\${i}\\n\`);
    expect(firstRun ? 1 : 2).toBe(2);
  });
}
`,
      );

      const res = runScript(["twenty.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toContain("Retrying 20 failed E2E test(s) after resetting tmux: twenty.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::twenty.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs.filter((r) => r === "sentinel")).toHaveLength(1);
      expect(runs.filter((r) => r.startsWith("flaky-"))).toHaveLength(40);
    });
  });

  test("falls back to whole-file retry on an unhandled error summary", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "unhandled-once");
      writeFileSync(
        join(dir, "unhandled-error.test.ts"),
        `import { afterAll, test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
test("passing sibling", () => {
  appendFileSync(log, "sibling\\n");
  expect(1).toBe(1);
});
test("flaky target", () => {
  appendFileSync(log, "flaky\\n");
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    expect(1).toBe(2);
  }
});
afterAll(() => {
  if (readFileMarker()) {
    queueMicrotask(() => {
      throw new Error("unhandled between tests");
    });
  }
});
function readFileMarker() {
  const donePath = ${JSON.stringify(join(dir, "unhandled-done"))};
  if (!existsSync(donePath)) {
    writeFileSync(donePath, "1");
    return true;
  }
  return false;
}
`,
      );

      const res = runScript(["unhandled-error.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).toBe(0);
      expect(out).toMatch(/\b1 error\b/);
      expect(out).toContain("Retrying failed E2E file after resetting tmux: unhandled-error.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::unhandled-error.test.ts");
      const runs = readFileSync(logPath, "utf8").trim().split("\n");
      expect(runs).toEqual(["sibling", "flaky", "sibling", "flaky"]);
    });
  });

  test("runs remaining units after a failing unit with separate tmux dirs and returns aggregate status", () => {
    withFixtureDir((dir, runScript) => {
      const logPath = join(dir, "runs.log");
      const markerPath = join(dir, "u2-flaky-once");
      writeFileSync(
        join(dir, "u1-fail.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
test("u1 always fails", () => {
  appendFileSync(log, \`u1:\${process.env.TMUX_TMPDIR ?? ""}\\n\`);
  expect(1).toBe(2);
});
`,
      );
      writeFileSync(
        join(dir, "u2-flaky.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
const marker = ${JSON.stringify(markerPath)};
test("u2 sibling", () => {
  appendFileSync(log, \`u2-sib:\${process.env.TMUX_TMPDIR ?? ""}\\n\`);
  expect(1).toBe(1);
});
test("u2 flaky", () => {
  appendFileSync(log, \`u2-flaky:\${process.env.TMUX_TMPDIR ?? ""}\\n\`);
  if (!existsSync(marker)) {
    writeFileSync(marker, "1");
    expect(1).toBe(2);
  }
});
`,
      );
      writeFileSync(
        join(dir, "u3-pass.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync } from "node:fs";
const log = ${JSON.stringify(logPath)};
test("u3 passes", () => {
  appendFileSync(log, \`u3:\${process.env.TMUX_TMPDIR ?? ""}\\n\`);
  expect(1).toBe(1);
});
`,
      );

      const res = runScript(["u1-fail.test.ts", "u2-flaky.test.ts", "u3-pass.test.ts"]);
      const out = res.stdout.toString("utf8") + res.stderr.toString("utf8");
      expect(res.exitCode).not.toBe(0);
      expect(out).not.toContain("::warning title=E2E passed only on retry::u1-fail.test.ts");
      expect(out).toContain("::warning title=E2E passed only on retry::u2-flaky.test.ts");
      expect(out).not.toContain("::warning title=E2E passed only on retry::u3-pass.test.ts");

      const entries = readFileSync(logPath, "utf8")
        .trim()
        .split("\n")
        .map((line) => {
          const sep = line.indexOf(":");
          return { tag: line.slice(0, sep), tmux: line.slice(sep + 1) };
        });
      expect(entries.map((e) => e.tag)).toEqual(["u1", "u1", "u2-sib", "u2-flaky", "u2-flaky", "u3"]);
      const u1Tmux = entries.find((e) => e.tag === "u1")!.tmux;
      const u2Tmux = entries.find((e) => e.tag === "u2-flaky")!.tmux;
      const u3Tmux = entries.find((e) => e.tag === "u3")!.tmux;
      expect(new Set([u1Tmux, u2Tmux, u3Tmux]).size).toBe(3);
      expect(entries.filter((e) => e.tag === "u2-flaky").every((e) => e.tmux === u2Tmux)).toBe(true);
    });
  });
});
