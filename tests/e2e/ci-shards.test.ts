import { describe, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { buildShardPlan, restrictToFiles, selectShard, shardUnits } from "./ci-shards";

const files = ["a.test.ts", "b.test.ts", "c.test.ts", "d.test.ts"];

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
    const runStep = job.steps.find((step) => step.run?.includes("bun ci-shards.ts"));
    expect(runStep?.run).toContain('--shard-count "${{ strategy.job-total }}"');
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

  // TmuxSession writes every name of fx's environment into a tmux command,
  // which tmux caps at 16 KiB, and tests build that environment from
  // process.env. So the part's names must not stay in it.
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
  test("each file split into parts runs every one of its tests in exactly one part", () => {
    const weights = JSON.parse(
      readFileSync(join(import.meta.dir, "macos-shard-weights.json"), "utf8"),
    ) as Array<{ file: string; parts?: number }>;
    const split = weights.filter((entry) => entry.parts !== undefined && entry.parts > 1);
    expect(split.length).toBeGreaterThan(0);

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

    for (const entry of split) {
      // A test registered through bun:test itself would run in every part.
      expect(readFileSync(join(import.meta.dir, entry.file), "utf8")).not.toContain('from "bun:test"');
      const all = listTests(entry.file, "");
      expect(all.length).toBeGreaterThan(0);
      const parts = Array.from({ length: entry.parts! }, (_, index) => listTests(entry.file, `${index + 1}/${entry.parts}`));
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
