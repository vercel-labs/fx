import { describe, expect, test } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative } from "node:path";
import { buildShardPlan, restrictToFiles, selectShard, shardUnits } from "./ci-shards";
import { parsePart } from "./e2e-part";
import { TMUX_NO_CONFIG, tmux, tmuxStatus } from "./tmux-helpers";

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
    // A listed file needs no read, and a search of the raw bytes skips a file
    // that never names platform before any decoding.
    const missing = rootTests.filter((name) => {
      if ((listed as string[]).includes(name)) return false;
      const bytes = readFileSync(join(import.meta.dir, name));
      return bytes.indexOf("platform") >= 0 && platformBranch.test(bytes.toString("utf8"));
    });
    expect(missing).toEqual([]);
    // It reads every root test file, which on a loaded runner can pass Bun's
    // 5 s default.
  }, 30_000);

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

  // The scheduled full macOS run plans every root file from it, and the pull
  // request run narrows it to the platform list.
  test("macos-shard-weights.json lists every root E2E file once, in sorted order, with positive integer weights", () => {
    const weights: unknown = JSON.parse(
      readFileSync(join(import.meta.dir, "macos-shard-weights.json"), "utf8"),
    );
    expect(Array.isArray(weights)).toBe(true);
    const entries = weights as Array<{ file: string; weight: number }>;
    const weightFiles = entries.map((entry) => entry.file);
    expect(weightFiles).toEqual([...rootTests].sort());
    for (const file of listed as string[]) expect(weightFiles).toContain(file);
    for (const entry of entries) {
      expect(Number.isSafeInteger(entry.weight)).toBe(true);
      expect(entry.weight).toBeGreaterThan(0);
    }
  });

  // ci-run-files.sh runs a failed file or part a second time, so each macOS
  // shard must fit its job's time limit with one more run of its biggest one.
  // On macOS CI the steps before the tests took 51 to 105 s and the native SDK
  // addon step 232 to 303 s. The pull request run plans the platform list;
  // the scheduled full run plans every root file.
  for (const { workflowFile, jobName, onlyList } of [
    { workflowFile: "pr.yml", jobName: "macos-e2e", onlyList: ["--only", "macos-platform-tests.json"] },
    { workflowFile: "nightly.yml", jobName: "macos-e2e", onlyList: [] as string[] },
  ]) {
    test(`every macOS shard in ${workflowFile} fits its time limit with one retry of its biggest file`, () => {
      const setupSeconds = 150;
      const nativeSdkSeconds = 360;
      const spareSeconds = 600;
      const workflow = Bun.YAML.parse(
        readFileSync(join(import.meta.dir, "..", "..", ".github", "workflows", workflowFile), "utf8"),
      ) as {
        jobs: Record<string, {
          "runs-on": string;
          "timeout-minutes": number;
          steps: Array<{ name?: string; run?: string }>;
          strategy: { matrix: { shard: Array<{ index: number; label: string; native_sdk?: boolean }> } };
        }>;
      };
      const job = workflow.jobs[jobName]!;
      expect(job["runs-on"]).toBe("macos-15");
      const shards = job.strategy.matrix.shard;
      expect(shards.map((shard) => shard.index)).toEqual(shards.map((_, index) => index));
      expect(shards.map((shard) => shard.label)).toEqual(shards.map((_, index) => `${index + 1}/${shards.length}`));
      const runSteps = job.steps.filter((step) => plannerShardCounts(step.run ?? "").length > 0);
      expect(runSteps).toHaveLength(1);
      const runStep = runSteps[0]!.run!;
      expect(plannerShardCounts(runStep)).toEqual([JOB_TOTAL]);
      expect(runStep).toContain("--weights macos-shard-weights.json");
      expect(runStep.includes("--only macos-platform-tests.json")).toBe(onlyList.length > 0);
      expect(runStep).toContain('./ci-run-files.sh "${files[@]}"');
      const limitSeconds = job["timeout-minutes"] * 60;

      const weights = JSON.parse(
        readFileSync(join(import.meta.dir, "macos-shard-weights.json"), "utf8"),
      ) as Array<{ file: string; weight: number; parts?: number }>;
      const weightByUnit = new Map(
        weights.flatMap((entry) => shardUnits({ parts: 1, ...entry })).map((unit) => [unit.unit, unit.weight]),
      );

      const planned: string[] = [];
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
            ...onlyList,
            "--weights",
            "macos-shard-weights.json",
          ],
          cwd: import.meta.dir,
          stdout: "pipe",
          stderr: "pipe",
        });
        expect(result.exitCode).toBe(0);
        const units = result.stdout.toString("utf8").trim().split("\n").filter(Boolean);
        planned.push(...units);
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
      // The full run runs every unit of every root file exactly once.
      if (onlyList.length === 0) expect(planned.sort()).toEqual([...weightByUnit.keys()].sort());
    });
  }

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
        JSON.stringify([...baseWeights, { file: "no-such-file.test.ts", weight: 1 }]),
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
      expect(extraRun.stderr.toString("utf8")).toContain("stale manifest entry: no-such-file.test.ts");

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
  function runFiles(
    args: string[],
    env: { FX_E2E_PART?: string; FAIL_ONCE?: string; FAIL_ALWAYS?: string; TMUX?: string; TMUX_PANE?: string; LINK_TO?: string; LINK_DIR?: string; FX_E2E_NO_RETRY?: string },
  ) {
    const root = mkdtempSync(join(tmpdir(), "fx-ci-run-files-"));
    try {
      const seenPath = join(root, "seen.jsonl");
      const tmuxSeenPath = join(root, "tmux-seen.jsonl");
      const failedOnce = join(root, "failed-once");
      copyFileSync(join(import.meta.dir, "ci-run-files.sh"), join(root, "ci-run-files.sh"));
      // ci-run-files.sh reads which tests failed with this helper beside it.
      copyFileSync(join(import.meta.dir, "ci-retry-filter.ts"), join(root, "ci-retry-filter.ts"));
      writeFileSync(
        join(root, "probe.test.ts"),
        [
          `import { appendFileSync, existsSync, mkdirSync, symlinkSync, writeFileSync } from "node:fs";`,
          `import { test } from "bun:test";`,
          `const part = process.env.FX_E2E_PART ?? null;`,
          // With LINK_TO, a link among the unit's sockets that leads to it.
          `if (process.env.LINK_TO) {`,
          `  const servers = \`\${process.env.TMUX_TMPDIR}/tmux-\${process.getuid?.() ?? 0}\`;`,
          `  mkdirSync(servers, { recursive: true, mode: 0o700 });`,
          `  if (!existsSync(\`\${servers}/link\`)) symlinkSync(process.env.LINK_TO, \`\${servers}/link\`);`,
          `}`,
          // With LINK_DIR, a link among the unit's socket folders that leads to it.
          `if (process.env.LINK_DIR) {`,
          `  mkdirSync(process.env.TMUX_TMPDIR, { recursive: true, mode: 0o700 });`,
          `  if (!existsSync(\`\${process.env.TMUX_TMPDIR}/tmux-linked\`)) symlinkSync(process.env.LINK_DIR, \`\${process.env.TMUX_TMPDIR}/tmux-linked\`);`,
          `}`,
          `appendFileSync(${JSON.stringify(seenPath)}, JSON.stringify(part) + "\\n");`,
          `appendFileSync(${JSON.stringify(tmuxSeenPath)}, JSON.stringify(process.env.TMUX ?? null) + "\\n");`,
          `if (process.env.FX_E2E_NO_RETRY !== undefined) throw new Error("the retry choice reached the test");`,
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
        TMUX: env.TMUX,
        TMUX_PANE: env.TMUX_PANE,
        LINK_TO: env.LINK_TO,
        LINK_DIR: env.LINK_DIR,
        FX_E2E_NO_RETRY: env.FX_E2E_NO_RETRY,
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
      const tmuxSeen = existsSync(tmuxSeenPath)
        ? readFileSync(tmuxSeenPath, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line) as string | null)
        : [];
      return {
        exitCode: result.exitCode,
        stdout: result.stdout.toString("utf8"),
        stderr: result.stderr.toString("utf8"),
        seen,
        tmuxSeen,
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

  test("ci-run-files.sh with FX_E2E_NO_RETRY=1 fails a unit that fails once, with no retry", () => {
    const run = runFiles(["probe.test.ts#1/2", "probe.test.ts#2/2"], { FAIL_ONCE: "1/2", FX_E2E_NO_RETRY: "1" });
    expect(run.exitCode).toBe(1);
    expect(run.seen).toEqual(["1/2", "2/2"]);
    expect(run.stdout).toContain("E2E unit failed, and FX_E2E_NO_RETRY=1 allows no retry: probe.test.ts#1/2\n");
    expect(run.stdout).not.toContain("Retrying");
  }, 60_000);

  // Run from a developer's tmux pane, ci-run-files.sh inherits TMUX, which
  // makes tmux find the developer's server in place of the script's own, and
  // its kill-server would stop it. A private server, under a TMUX_TMPDIR
  // of its own, stands in for the developer's here.
  test.skipIf(!Bun.which("tmux"))("ci-run-files.sh never reaches the tmux server that TMUX names", () => {
    const outer = mkdtempSync(join(tmpdir(), "fx-outer-tmux-"));
    const tmuxEnv: Record<string, string> = { TMUX_TMPDIR: outer };
    for (const [key, value] of Object.entries(process.env)) {
      if (value !== undefined && key !== "TMUX" && key !== "TMUX_PANE" && key !== "TMUX_TMPDIR") tmuxEnv[key] = value;
    }
    const outerServer = { server: `fx-outer-${process.pid}`, env: tmuxEnv, stdio: "pipe" as const };
    const show = (format: string) => tmux(["display-message", "-p", format], { ...outerServer, encoding: "utf8" }).trim();
    try {
      expect(tmuxStatus([...TMUX_NO_CONFIG, "new-session", "-d", "-s", "outer"], outerServer)).toBe(0);
      // A failing first run makes the script reset its server, then reset it
      // again at the end.
      const run = runFiles(["probe.test.ts#1/2", "probe.test.ts"], {
        FAIL_ONCE: "1/2",
        TMUX: `${show("#{socket_path}")},${show("#{pid}")},0`,
        TMUX_PANE: "%0",
      });
      expect(tmuxStatus(["has-session", "-t", "outer"], outerServer)).toBe(0);
      expect(run.exitCode).toBe(0);
      expect(run.seen).toEqual(["1/2", "1/2", null]);
      expect(run.tmuxSeen).toEqual([null, null, null]);
    } finally {
      tmuxStatus(["kill-server"], outerServer);
      rmSync(outer, { recursive: true, force: true });
    }
  }, 60_000);

  // A link among the unit's sockets could lead to a server outside the unit;
  // ci-run-files.sh stops only real sockets.
  test.skipIf(!Bun.which("tmux"))("ci-run-files.sh never stops a server that a link among its sockets leads to", () => {
    const outer = mkdtempSync(join("/tmp", "fx-link-tmux-"));
    const tmuxEnv: Record<string, string> = { TMUX_TMPDIR: outer };
    for (const [key, value] of Object.entries(process.env)) {
      if (value !== undefined && key !== "TMUX" && key !== "TMUX_PANE" && key !== "TMUX_TMPDIR") tmuxEnv[key] = value;
    }
    const outerServer = { server: `fx-link-${process.pid}`, env: tmuxEnv, stdio: "pipe" as const };
    try {
      expect(tmuxStatus([...TMUX_NO_CONFIG, "new-session", "-d", "-s", "outer", "sleep 60"], outerServer)).toBe(0);
      const socket = tmux(["display-message", "-p", "#{socket_path}"], { ...outerServer, encoding: "utf8" }).trim();
      // A failing first run makes the script reset its servers twice.
      const run = runFiles(["probe.test.ts#1/2", "probe.test.ts"], { FAIL_ONCE: "1/2", LINK_TO: socket });
      expect(run.exitCode).toBe(0);
      expect(tmuxStatus(["has-session", "-t", "outer"], outerServer)).toBe(0);
    } finally {
      tmuxStatus(["kill-server"], outerServer);
      rmSync(outer, { recursive: true, force: true });
    }
  }, 60_000);

  // A linked tmux-* folder could lead reset_tmux to the sockets of a server
  // outside the unit: it stops only sockets in real folders.
  test.skipIf(!Bun.which("tmux"))("ci-run-files.sh never stops a server in a folder that a link among its socket folders leads to", () => {
    const outer = mkdtempSync(join("/tmp", "fx-link-dir-tmux-"));
    const tmuxEnv: Record<string, string> = { TMUX_TMPDIR: outer };
    for (const [key, value] of Object.entries(process.env)) {
      if (value !== undefined && key !== "TMUX" && key !== "TMUX_PANE" && key !== "TMUX_TMPDIR") tmuxEnv[key] = value;
    }
    const outerServer = { server: `fx-link-dir-${process.pid}`, env: tmuxEnv, stdio: "pipe" as const };
    try {
      expect(tmuxStatus([...TMUX_NO_CONFIG, "new-session", "-d", "-s", "outer", "sleep 60"], outerServer)).toBe(0);
      const socket = tmux(["display-message", "-p", "#{socket_path}"], { ...outerServer, encoding: "utf8" }).trim();
      // A failing first run makes the script reset its servers twice.
      const run = runFiles(["probe.test.ts#1/2", "probe.test.ts"], { FAIL_ONCE: "1/2", LINK_DIR: dirname(socket) });
      expect(run.exitCode).toBe(0);
      expect(tmuxStatus(["has-session", "-t", "outer"], outerServer)).toBe(0);
    } finally {
      tmuxStatus(["kill-server"], outerServer);
      rmSync(outer, { recursive: true, force: true });
    }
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

describe("TLA+ driver binary", () => {
  test("the TLA+ drivers take their binary from FX_TLA_BIN, never from FX_BIN, which fx sets for every command", () => {
    const repo = join(import.meta.dir, "..", "..");
    const sources: string[] = [];
    const walk = (dir: string) => {
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        if (entry.name === "node_modules" || entry.name.startsWith(".")) continue;
        const path = join(dir, entry.name);
        if (entry.isDirectory()) walk(path);
        else if (/\.(ts|mjs|sh)$/.test(entry.name)) sources.push(path);
      }
    };
    walk(join(repo, "tests", "tla"));

    // A read of FX_BIN, or a value set for it, in a driver or its checker.
    // FX_BIN alone in a driver is the constant from tests/evals/eval-helpers.ts.
    const scriptUses = /\bFX_BIN=|\$\{?FX_BIN\b/;
    const driverUses = /\b(?:process|Bun)\.env(?:\.FX_BIN\b|\[\s*["']FX_BIN["']\s*\])|\bFX_BIN\s*:|\bFX_BIN=/;
    let reads = 0;
    const found: string[] = [];
    for (const path of sources) {
      // Each pattern names FX_TLA_BIN or FX_BIN: a search of the raw bytes
      // skips a file, or a pattern, without its word before any decoding.
      const bytes = readFileSync(path);
      const namesTlaBin = bytes.indexOf("FX_TLA_BIN") >= 0;
      const namesBin = bytes.indexOf("FX_BIN") >= 0;
      if (!namesTlaBin && !namesBin) continue;
      const source = bytes.toString("utf8");
      if (namesTlaBin) reads += source.match(/process\.env\.FX_TLA_BIN\b/g)?.length ?? 0;
      if (!namesBin) continue;
      const uses = path.endsWith(".sh") ? scriptUses : driverUses;
      source.split("\n").forEach((line, index) => {
        if (uses.test(line)) found.push(`${relative(repo, path)}:${index + 1}`);
      });
    }
    expect(reads).toBeGreaterThan(0);
    expect(found).toEqual([]);
    // It reads every driver and checker under tests/tla, which on a loaded
    // runner can pass Bun's 5 s default.
  }, 30_000);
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

  // The scheduled full macOS run names the failed files in its issue from
  // this list (.github/workflows/nightly.yml).
  test("FX_E2E_FAILED_UNITS lists each unit that still fails after its retry, and the tests never see it", () => {
    withFixtureDir((dir) => {
      const seenPath = join(dir, "seen.log");
      const markerPath = join(dir, "failed-once");
      const failedList = join(dir, "failed-units.txt");
      const record = `appendFileSync(${JSON.stringify(seenPath)}, (process.env.FX_E2E_FAILED_UNITS ?? "unset") + "\\n");`;
      writeFileSync(
        join(dir, "passes.test.ts"),
        `import { test } from "bun:test";\nimport { appendFileSync } from "node:fs";\n${record}\ntest("passes", () => {});\n`,
      );
      writeFileSync(
        join(dir, "flaky.test.ts"),
        `import { test, expect } from "bun:test";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
${record}
test("fails once", () => {
  if (!existsSync(${JSON.stringify(markerPath)})) {
    writeFileSync(${JSON.stringify(markerPath)}, "1");
    expect(1).toBe(2);
  }
});
`,
      );
      writeFileSync(
        join(dir, "always-fail.test.ts"),
        `import { test, expect } from "bun:test";\nimport { appendFileSync } from "node:fs";\n${record}\ntest("always fails", () => { expect(1).toBe(2); });\n`,
      );
      writeFileSync(
        join(dir, "crash.test.ts"),
        `import { appendFileSync } from "node:fs";\n${record}\nthrow new Error("load failure");\n`,
      );

      const res = Bun.spawnSync(
        ["bash", join(dir, "ci-run-files.sh"), "passes.test.ts", "flaky.test.ts", "always-fail.test.ts", "crash.test.ts"],
        {
          cwd: dir,
          env: { ...process.env, RUNNER_TEMP: join(dir, "tmp"), FX_SOUND: "0", FX_E2E_FAILED_UNITS: failedList },
          stdout: "pipe",
          stderr: "pipe",
        },
      );
      expect(res.exitCode).not.toBe(0);
      expect(readFileSync(failedList, "utf8")).toBe("always-fail.test.ts\ncrash.test.ts\n");
      const seen = readFileSync(seenPath, "utf8").trim().split("\n");
      expect(seen.length).toBeGreaterThanOrEqual(4);
      expect(new Set(seen)).toEqual(new Set(["unset"]));
    });
  });

  test("without FX_E2E_FAILED_UNITS a failing run writes no list", () => {
    withFixtureDir((dir, runScript) => {
      writeFileSync(
        join(dir, "always-fail.test.ts"),
        `import { test, expect } from "bun:test";\ntest("always fails", () => { expect(1).toBe(2); });\n`,
      );
      const before = readdirSync(dir).sort();
      const res = runScript(["always-fail.test.ts"]);
      expect(res.exitCode).not.toBe(0);
      expect(readdirSync(dir).filter((name) => name !== "tmp").sort()).toEqual(before);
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

  test("falls back to a short private /tmp dir and removes it when RUNNER_TEMP is unset and TMPDIR is too long", () => {
    withFixtureDir((dir) => {
      const longTmp = join(dir, "a-very-long-temporary-directory-that-exceeds-sun-path");
      mkdirSync(longTmp, { recursive: true });
      const seenPath = join(dir, "tmux-dir.txt");
      writeFileSync(
        join(dir, "ok.test.ts"),
        `import { test, expect } from "bun:test";
import { writeFileSync } from "node:fs";
test("ok", () => {
  writeFileSync(${JSON.stringify(seenPath)}, process.env.TMUX_TMPDIR ?? "");
  expect(1).toBe(1);
});
`,
      );
      const env: Record<string, string> = {};
      for (const [k, v] of Object.entries(process.env)) {
        if (v !== undefined && k !== "RUNNER_TEMP") env[k] = v;
      }
      env.TMPDIR = longTmp;
      env.FX_SOUND = "0";
      const res = Bun.spawnSync(["bash", join(dir, "ci-run-files.sh"), "ok.test.ts"], {
        cwd: dir,
        env,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(res.exitCode, res.stderr.toString("utf8")).toBe(0);
      const tmuxDir = readFileSync(seenPath, "utf8");
      expect(tmuxDir).toMatch(/^\/tmp\/fx-e2e-[^/]+\/fx-e2e-tmux-0$/);
      expect(existsSync(dirname(tmuxDir))).toBe(false);
    });
  });
});

// Each place in a file under tests/e2e that starts fx directly: FX_BIN as the
// program of a spawn or exec call, or a path to zig-out/bin/fx built from the
// checkout. fx-spawn.ts is the door for those starts; TmuxSession and runFx
// build their own command. Each start is `file:line: text`.
//
// The scan reads the source text. It sees FX_BIN only where it is the
// program, so a start through another program (`sh -c 'exec "$0"' FX_BIN`) or
// through a variable that holds FX_BIN passes. conformance/ is its own npm
// package, and starts the fx path its runner gives it.
function directFxStarts(root: string): string[] {
  const doors = new Set(["fx-spawn.ts"]);
  const programStart = /(?<![\w$])[\w$.]*(?:[sS]pawn|[eE]xec)[\w$]*\s*\(\s*(?:\{\s*cmd\s*:\s*)?\[?\s*FX_BIN\b/g;
  const binPath = /(?<![\w$.])(?:resolve|join)\(\s*(?:import\.meta\.dir(?:name)?|__dirname|REPO_ROOT)\s*,[^)]*?(?:zig-out\/bin\/fx\b|["']zig-out["']\s*,\s*["']bin["']\s*,\s*["']fx["'])/g;
  const starts: string[] = [];
  const walk = (dir: string) => {
    const entries = readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
      const path = join(dir, entry.name);
      const name = relative(root, path);
      if (entry.isDirectory()) {
        if (entry.name !== "node_modules" && name !== "conformance") walk(path);
        continue;
      }
      if (!/\.(ts|mjs|js)$/.test(entry.name) || doors.has(name)) continue;
      // Each pattern names its own word: a search of the raw bytes skips a
      // file, or a pattern, without it before any decoding. Most of the time
      // is the patterns' own, so binPath runs only where zig-out is.
      const bytes = readFileSync(path);
      const namesBin = bytes.indexOf("FX_BIN") >= 0;
      const namesZigOut = bytes.indexOf("zig-out") >= 0;
      if (!namesBin && !namesZigOut) continue;
      const text = bytes.toString("utf8");
      const matches = [
        ...(namesBin ? text.matchAll(programStart) : []),
        ...(namesZigOut ? text.matchAll(binPath) : []),
      ].sort((a, b) => a.index - b.index);
      for (const match of matches) {
        const line = text.slice(0, match.index).split("\n").length;
        starts.push(`${name}:${line}: ${match[0].replace(/\s+/g, " ")}`);
      }
    }
  };
  walk(root);
  return starts;
}

describe("fx process door", () => {
  test("no file in tests/e2e starts FX_BIN or a path to zig-out/bin/fx outside fx-spawn.ts", () => {
    expect(directFxStarts(import.meta.dir)).toEqual([]);
    // It reads every source file under tests/e2e, which on a loaded runner
    // can pass Bun's 5 s default.
  }, 30_000);

  test("the scan sees each form of a direct start, and passes the door and a shell command", () => {
    // Each "@" keeps this file's own text out of the scan; the files get the
    // text without it.
    const write = (path: string, lines: string[]) => writeFileSync(path, lines.join("\n").replaceAll("@", ""));
    const dir = mkdtempSync(join(tmpdir(), "fx-door-scan-"));
    try {
      mkdirSync(join(dir, "conformance"));
      mkdirSync(join(dir, "sub"));
      write(join(dir, "fx-spawn.ts"), ["spawn(@FX_BIN, args);"]);
      write(join(dir, "conformance", "client.ts"), ["spawn(@FX_BIN, args);"]);
      write(join(dir, "a.test.ts"), [
        'spawn(@FX_BIN, ["acp"], { env });',
        'nodeSpawn(@FX_BIN, ["acp"]);',
        'Bun.spawn([@FX_BIN, "ask"], { env });',
        "Bun.spawnSync({",
        '  cmd: [@FX_BIN, "replay", tape],',
        "});",
        "execFileSync(",
        "  @FX_BIN,",
        '  ["replay", tape],',
        ");",
        'const fx = resolve(@import.meta.dir, "../../zig-out/bin/fx");',
        'const other = join(@REPO_ROOT, "zig-out", "bin", "fx");',
      ]);
      write(join(dir, "sub", "b.ts"), [
        'bunSpawnFx(["ask"], { env });',
        'spawnFxSync(["--version"]);',
        "TmuxSession.create({ cmd: shellQuote(FX_BIN) });",
        "Bun.spawn([\"sh\", \"-c\", 'exec \"$0\"', FX_BIN]);",
        'const fake = join(repo, "zig-out", "bin", "fx");',
        "spawnSync(FX_BIN_DIR, []);",
      ]);
      // A file that names only one of the two words, or neither, so each
      // branch of the scan's search of the raw bytes runs.
      write(join(dir, "only-bin.ts"), ['execFileSync(@FX_BIN, ["--version"]);']);
      write(join(dir, "only-zig-out.ts"), ['const fx = join(@__dirname, "zig-out/bin/fx");']);
      write(join(dir, "neither.ts"), ['spawn("sh", ["-c", "exit 0"]);']);
      expect(directFxStarts(dir)).toEqual([
        "a.test.ts:1: spawn(@FX_BIN",
        "a.test.ts:2: nodeSpawn(@FX_BIN",
        "a.test.ts:3: Bun.spawn([@FX_BIN",
        "a.test.ts:4: Bun.spawnSync({ cmd: [@FX_BIN",
        "a.test.ts:7: execFileSync( @FX_BIN",
        'a.test.ts:11: resolve(@import.meta.dir, "../../zig-out/bin/fx',
        'a.test.ts:12: join(@REPO_ROOT, "zig-out", "bin", "fx"',
        "only-bin.ts:1: execFileSync(@FX_BIN",
        'only-zig-out.ts:1: join(@__dirname, "zig-out/bin/fx',
      ].map((start) => start.replaceAll("@", "")));
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

// Scans `text` starting at `{` (at `openBrace`) and returns the index of its
// matching `}`, skipping comments and quoted strings so braces inside strings
// or regexes do not throw off nesting.
function matchingCloseBrace(text: string, openBrace: number): number {
  let depth = 0;
  for (let i = openBrace; i < text.length; i += 1) {
    const c = text[i]!;
    const next = text[i + 1];
    if (c === "/" && next === "/") {
      i += 2;
      while (i < text.length && text[i] !== "\n") i += 1;
      continue;
    }
    if (c === "/" && next === "*") {
      i += 2;
      while (i + 1 < text.length && !(text[i] === "*" && text[i + 1] === "/")) i += 1;
      i += 1;
      continue;
    }
    if (c === "'" || c === '"' || c === "`") {
      const quote = c;
      i += 1;
      while (i < text.length) {
        if (text[i] === "\\") {
          i += 2;
          continue;
        }
        if (text[i] === quote) break;
        i += 1;
      }
      continue;
    }
    if (c === "\\") {
      i += 1;
      continue;
    }
    if (c === "{") {
      depth += 1;
    } else if (c === "}") {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return -1;
}

function matchingStatementEnd(text: string, start: number): number {
  let depth = 0;
  for (let i = start; i < text.length; i += 1) {
    const c = text[i]!;
    const next = text[i + 1];
    if (c === "/" && next === "/") {
      i += 2;
      while (i < text.length && text[i] !== "\n") i += 1;
      if (depth === 0) return i;
      continue;
    }
    if (c === "/" && next === "*") {
      i += 2;
      while (i + 1 < text.length && !(text[i] === "*" && text[i + 1] === "/")) i += 1;
      i += 1;
      continue;
    }
    if (c === "'" || c === '"' || c === "`") {
      const quote = c;
      i += 1;
      while (i < text.length) {
        if (text[i] === "\\") {
          i += 2;
          continue;
        }
        if (text[i] === quote) break;
        i += 1;
      }
      continue;
    }
    if (c === "\\") {
      i += 1;
      continue;
    }
    if (c === "(" || c === "[" || c === "{") {
      depth += 1;
    } else if (c === ")" || c === "]" || c === "}") {
      depth = Math.max(0, depth - 1);
    } else if ((c === ";" || c === "\n") && depth === 0) {
      return i;
    }
  }
  return text.length;
}

function lineNumberAt(text: string, offset: number): number {
  let line = 1;
  for (let i = 0; i < offset; i += 1) {
    if (text.charCodeAt(i) === 10) line += 1;
  }
  return line;
}

function callsIdentifier(body: string, name: string): boolean {
  const pattern = new RegExp(`(?<![\\w$.])${name}\\s*\\(`);
  return pattern.test(body);
}

// Each test, `beforeEach`, or helper block in a `tests/e2e/*.test.ts` file that
// both installs a `SKILL.md` file and creates a fixture directory with raw
// `mkdtempSync` / `mkdtemp` (directly, via `fs.mkdtempSync` / `fs.promises.mkdtemp`,
// or through a local function or arrow helper in the same file). Skill search
// matches `Skill.path`, so raw `mkdtemp` suffixes can match alphabetic skill
// queries; skill fixtures must use `makeSkillFixtureRoot()` or
// `createIsolatedTestHome()` from `tests/evals/eval-helpers.ts`.
function rawSkillFixtureRoots(root: string): string[] {
  const skillFile = ["SKILL", "md"].join(".");
  const mkdtempWord = ["mkd", "temp"].join("");
  const skillWrite = new RegExp(
    `(?:\\bwriteFile(?:Sync)?\\s*\\([^)]*${skillFile.replace(".", "\\.")}\\b|\\bjoin\\s*\\([^)]*["'\`][^"'\`]*${skillFile.replace(".", "\\.")}["'\`]|["'\`][^"'\`]*/${skillFile.replace(".", "\\.")}["'\`]\\s*:)`,
  );
  const mkdtempCall = new RegExp(`(?<![\\w$])(?:${mkdtempWord}Sync|${mkdtempWord})\\s*\\(`);
  const fnHeader = /^[ \t]*(?:export\s+)?(?:async\s+)?function\s+(\w+)\s*\(/gm;
  const arrowHeader = /^[ \t]*(?:export\s+)?(?:const|let)\s+(\w+)\s*=\s*(?:async\s+)?(?:\([^)]*\)|\w+)(?:\s*:\s*[^=]+)?\s*=>/gm;
  const testHeader = /(?<![\w$.])(?:test(?:\.(?:skipIf|if|only|todo|concurrent)\([^)]*\))?|tmuxTest)\s*\(/g;
  const hookHeader = /(?<![\w$.])(?:beforeEach|beforeAll)\s*\(/g;
  const describeHeader = /(?<![\w$.])describe(?:\.(?:skipIf|if|only|skip)\([^)]*\))?\s*\(/g;
  const findings: string[] = [];

  const entries = readdirSync(root, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith(".test.ts")) continue;
    const path = join(root, entry.name);
    const bytes = readFileSync(path);
    if (bytes.indexOf(skillFile) < 0 || bytes.indexOf(mkdtempWord) < 0) continue;
    const text = bytes.toString("utf8");

    const functions = new Map<string, { line: number; body: string }>();
    for (const match of text.matchAll(fnHeader)) {
      const name = match[1]!;
      const openBrace = text.indexOf("{", match.index + match[0].length);
      if (openBrace < 0) continue;
      const closeBrace = matchingCloseBrace(text, openBrace);
      if (closeBrace < 0) continue;
      functions.set(name, {
        line: lineNumberAt(text, match.index),
        body: text.slice(openBrace, closeBrace + 1),
      });
    }
    for (const match of text.matchAll(arrowHeader)) {
      const name = match[1]!;
      let bodyStart = match.index + match[0].length;
      while (bodyStart < text.length && /\s/.test(text[bodyStart]!)) bodyStart += 1;
      let body = "";
      if (text[bodyStart] === "{") {
        const closeBrace = matchingCloseBrace(text, bodyStart);
        if (closeBrace < 0) continue;
        body = text.slice(bodyStart, closeBrace + 1);
      } else {
        const stmtEnd = matchingStatementEnd(text, bodyStart);
        body = text.slice(bodyStart, stmtEnd);
      }
      functions.set(name, {
        line: lineNumberAt(text, match.index),
        body,
      });
    }

    const mkdtempFns = new Set<string>();
    const skillFns = new Set<string>();
    for (const [name, fn] of functions) {
      if (mkdtempCall.test(fn.body)) mkdtempFns.add(name);
      if (skillWrite.test(fn.body)) skillFns.add(name);
    }
    let changed = true;
    while (changed) {
      changed = false;
      for (const [name, fn] of functions) {
        if (!mkdtempFns.has(name)) {
          for (const target of mkdtempFns) {
            if (callsIdentifier(fn.body, target)) {
              mkdtempFns.add(name);
              changed = true;
              break;
            }
          }
        }
        if (!skillFns.has(name)) {
          for (const target of skillFns) {
            if (callsIdentifier(fn.body, target)) {
              skillFns.add(name);
              changed = true;
              break;
            }
          }
        }
      }
    }

    const usesRawMkdtemp = (body: string): { direct: boolean; viaHelper?: string } => {
      if (mkdtempCall.test(body)) return { direct: true };
      const viaHelper = [...mkdtempFns].find((fn) => callsIdentifier(body, fn));
      return { direct: false, viaHelper };
    };

    const writesSkillIn = (body: string): boolean =>
      skillWrite.test(body) || [...skillFns].some((fn) => callsIdentifier(body, fn));

    const checkBlock = (label: string, line: number, body: string) => {
      if (!writesSkillIn(body)) return;
      const raw = usesRawMkdtemp(body);
      if (raw.direct) {
        findings.push(`${entry.name}:${line}: ${label} installs SKILL.md under raw mkdtemp`);
      } else if (raw.viaHelper) {
        findings.push(`${entry.name}:${line}: ${label} installs SKILL.md using ${raw.viaHelper}() which calls raw mkdtemp`);
      }
    };

    const describeRanges: Array<{ start: number; end: number }> = [];
    for (const match of text.matchAll(describeHeader)) {
      const arrow = text.indexOf("=>", match.index + match[0].length);
      if (arrow < 0 || arrow - match.index > 300) continue;
      const openBrace = text.indexOf("{", arrow);
      if (openBrace < 0 || openBrace - arrow > 20) continue;
      const closeBrace = matchingCloseBrace(text, openBrace);
      if (closeBrace < 0) continue;
      describeRanges.push({ start: openBrace, end: closeBrace });
    }
    const enclosingScope = (offset: number): { start: number; end: number } => {
      let best = { start: 0, end: text.length };
      for (const range of describeRanges) {
        if (range.start <= offset && offset <= range.end && (range.end - range.start) < (best.end - best.start)) {
          best = range;
        }
      }
      return best;
    };

    const mkdtempHookScopes: Array<{ line: number; scope: { start: number; end: number }; viaHelper?: string }> = [];
    for (const match of text.matchAll(hookHeader)) {
      const arrow = text.indexOf("=>", match.index + match[0].length);
      if (arrow < 0 || arrow - match.index > 100) continue;
      const openBrace = text.indexOf("{", arrow);
      if (openBrace < 0 || openBrace - arrow > 20) continue;
      const closeBrace = matchingCloseBrace(text, openBrace);
      if (closeBrace < 0) continue;
      const line = lineNumberAt(text, match.index);
      const body = text.slice(openBrace, closeBrace + 1);
      checkBlock("beforeEach", line, body);
      const raw = usesRawMkdtemp(body);
      if (raw.direct || raw.viaHelper) {
        mkdtempHookScopes.push({ line, scope: enclosingScope(match.index), viaHelper: raw.viaHelper });
      }
    }

    for (const [name, fn] of functions) {
      checkBlock(`function ${name}`, fn.line, fn.body);
    }

    for (const match of text.matchAll(testHeader)) {
      const arrow = text.indexOf("=>", match.index + match[0].length);
      if (arrow < 0 || arrow - match.index > 300) continue;
      const openBrace = text.indexOf("{", arrow);
      if (openBrace < 0 || openBrace - arrow > 20) continue;
      const closeBrace = matchingCloseBrace(text, openBrace);
      if (closeBrace < 0) continue;
      const line = lineNumberAt(text, match.index);
      const body = text.slice(openBrace, closeBrace + 1);
      const before = findings.length;
      checkBlock("test", line, body);
      if (findings.length === before && writesSkillIn(body)) {
        const hook = mkdtempHookScopes.find((h) => h.scope.start <= match.index && match.index <= h.scope.end);
        if (hook) {
          findings.push(
            hook.viaHelper
              ? `${entry.name}:${line}: test installs SKILL.md under beforeEach (line ${hook.line}) using ${hook.viaHelper}() which calls raw mkdtemp`
              : `${entry.name}:${line}: test installs SKILL.md under beforeEach (line ${hook.line}) which calls raw mkdtemp`,
          );
        }
      }
    }
  }
  return findings;
}

describe("skill fixture roots", () => {
  test("no e2e test file installs SKILL.md under a raw mkdtempSync folder", () => {
    expect(rawSkillFixtureRoots(import.meta.dir)).toEqual([]);
  }, 30_000);

  test("the scan catches direct, helper, arrow, fs.mkdtempSync, async mkdtemp, and beforeEach skill fixtures and allows makeSkillFixtureRoot", () => {
    // Each "@" keeps this file's own text out of the scan; the synthetic files
    // get the text without it.
    const write = (path: string, lines: string[]) => writeFileSync(path, lines.join("\n").replaceAll("@", ""));
    const dir = mkdtempSync(join(tmpdir(), "fx-skill-root-scan-"));
    try {
      write(join(dir, "direct.test.ts"), [
        'test("bad direct", () => {',
        '  const root = mkd@tempSync(join(tmpdir(), "fx-bad-"));',
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
      ]);
      write(join(dir, "helper.test.ts"), [
        "function makeRoot() {",
        '  return mkd@tempSync(join(tmpdir(), "fx-bad-helper-"));',
        "}",
        "function installSkill(home: string) {",
        '  writeFileSync(join(home, "SK@ILL.md"), "body");',
        "}",
        'test("bad helper", () => {',
        "  const root = makeRoot();",
        "  installSkill(root);",
        "});",
      ]);
      write(join(dir, "arrow-helper.test.ts"), [
        'const makeExprRoot = () => mkd@tempSync(join(tmpdir(), "fx-bad-arrow-"));',
        "const makeBlockRoot = async (): Promise<string> => {",
        '  return await fs.promises.mkd@temp(join(tmpdir(), "fx-bad-async-"));',
        "};",
        'test("bad expr arrow", () => {',
        "  const root = makeExprRoot();",
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
        'test("bad block arrow", async () => {',
        "  const root = await makeBlockRoot();",
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
      ]);
      write(join(dir, "fs-and-async.test.ts"), [
        'test("bad fs.mkd@tempSync", () => {',
        '  const root = fs.mkd@tempSync(join(tmpdir(), "fx-bad-fs-"));',
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
        'test("bad async mkd@temp", async () => {',
        '  const root = await mkd@temp(join(tmpdir(), "fx-bad-async-"));',
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
      ]);
      write(join(dir, "before-each.test.ts"), [
        "let root = \"\";",
        "beforeEach(() => {",
        '  root = mkd@tempSync(join(tmpdir(), "fx-bad-hook-"));',
        "});",
        'test("skill after beforeEach", () => {',
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
        'describe("self-contained beforeEach", () => {',
        "  beforeEach(() => {",
        '    const r = fs.mkd@tempSync(join(tmpdir(), "fx-bad-hook2-"));',
        '    writeFileSync(join(r, "SK@ILL.md"), "body");',
        "  });",
        "});",
      ]);
      write(join(dir, "clean.test.ts"), [
        "const makeRoot = () => makeSkillFixtureRoot();",
        'test("good skill", () => {',
        "  const root = makeRoot();",
        '  writeFileSync(join(root, "SK@ILL.md"), "body");',
        "});",
        'test("unrelated non-skill test", () => {',
        '  const root = mkd@tempSync(join(tmpdir(), "fx-non-skill-"));',
        '  writeFileSync(join(root, "notes.txt"), "ok");',
        "});",
      ]);
      expect(rawSkillFixtureRoots(dir)).toEqual([
        "arrow-helper.test.ts:5: test installs SKILL.md using makeExprRoot() which calls raw mkdtemp",
        "arrow-helper.test.ts:9: test installs SKILL.md using makeBlockRoot() which calls raw mkdtemp",
        "before-each.test.ts:9: beforeEach installs SKILL.md under raw mkdtemp",
        "before-each.test.ts:5: test installs SKILL.md under beforeEach (line 2) which calls raw mkdtemp",
        "direct.test.ts:1: test installs SKILL.md under raw mkdtemp",
        "fs-and-async.test.ts:1: test installs SKILL.md under raw mkdtemp",
        "fs-and-async.test.ts:5: test installs SKILL.md under raw mkdtemp",
        "helper.test.ts:7: test installs SKILL.md using makeRoot() which calls raw mkdtemp",
      ]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
