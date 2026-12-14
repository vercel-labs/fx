import { readFileSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";

export type ShardPlan = {
  shards: string[][];
  totals: number[];
};

type WeightEntry = {
  file: string;
  weight: number;
  parts: number;
};

function compareFilenames(left: string, right: string): number {
  return left < right ? -1 : left > right ? 1 : 0;
}

function parseManifest(value: unknown): WeightEntry[] {
  if (!Array.isArray(value)) throw new Error("shard weight manifest must be an array");

  const seen = new Set<string>();
  return value.map((entry, index) => {
    if (!entry || typeof entry !== "object") {
      throw new Error(`invalid manifest entry at index ${index}`);
    }
    const { file, weight, parts = 1 } = entry as Partial<WeightEntry>;
    if (typeof file !== "string" || !/^[^/\r\n]+\.test\.ts$/.test(file)) {
      throw new Error(`invalid manifest filename at index ${index}`);
    }
    if (seen.has(file)) throw new Error(`duplicate manifest entry: ${file}`);
    seen.add(file);
    if (typeof weight !== "number" ||
        !Number.isSafeInteger(weight) ||
        weight <= 0) {
      throw new Error(`weight must be a positive integer: ${file}`);
    }
    if (typeof parts !== "number" || !Number.isSafeInteger(parts) || parts <= 0) {
      throw new Error(`parts must be a positive integer: ${file}`);
    }
    return { file, weight, parts };
  });
}

// An entry with "parts" runs as that many units, <file>#<part>/<parts>, each
// with an equal share of its weight. tests/e2e/ci-run-files.sh runs a unit with
// FX_E2E_PART=<part>/<parts>, and tests/e2e/e2e-part.ts picks its tests.
export function shardUnits(entry: WeightEntry): Array<{ unit: string; weight: number }> {
  if (entry.parts === 1) return [{ unit: entry.file, weight: entry.weight }];
  const weight = Math.ceil(entry.weight / entry.parts);
  return Array.from({ length: entry.parts }, (_, index) => ({
    unit: `${entry.file}#${index + 1}/${entry.parts}`,
    weight,
  }));
}

// The manifest names each file once: every discovered file has a weight, and
// no weight names a file that is not there.
function checkCoverage(discovered: string[], manifest: WeightEntry[]): void {
  const discoveredSet = new Set(discovered);
  const weights = new Set(manifest.map((entry) => entry.file));
  const missing = [...discovered].sort(compareFilenames).filter((file) => !weights.has(file));
  if (missing.length > 0) throw new Error(`missing manifest entry: ${missing[0]}`);
  const stale = manifest
    .map((entry) => entry.file)
    .filter((file) => !discoveredSet.has(file))
    .sort(compareFilenames);
  if (stale.length > 0) throw new Error(`stale manifest entry: ${stale[0]}`);
}

// A weight manifest such as macos-shard-weights.json covers every root E2E
// file, so it is checked against all of them before a list narrows it.
export function checkManifestCovers(discoveredFiles: string[], manifestValue: unknown): void {
  checkCoverage(discoveredFiles, parseManifest(manifestValue));
}

export function buildShardPlan(
  discoveredFiles: string[],
  manifestValue: unknown,
  shardCount: number,
): ShardPlan {
  if (!Number.isSafeInteger(shardCount) || shardCount <= 0) {
    throw new Error("shard count must be a positive integer");
  }

  const discovered = [...discoveredFiles].sort(compareFilenames);
  if (new Set(discovered).size !== discovered.length) {
    throw new Error("discovered test filenames must be unique");
  }
  for (const file of discovered) {
    if (!/^[^/\r\n]+\.test\.ts$/.test(file)) {
      throw new Error(`invalid discovered test filename: ${file}`);
    }
  }

  const manifest = parseManifest(manifestValue);
  checkCoverage(discovered, manifest);

  const units = manifest.flatMap(shardUnits);
  const ordered = [...units].sort((left, right) =>
    right.weight - left.weight || compareFilenames(left.unit, right.unit)
  );
  const shards = Array.from({ length: shardCount }, () => [] as string[]);
  const totals = Array.from({ length: shardCount }, () => 0);
  for (const entry of ordered) {
    let target = 0;
    for (let index = 1; index < shardCount; index += 1) {
      if (totals[index]! < totals[target]!) target = index;
    }
    shards[target]!.push(entry.unit);
    totals[target]! += entry.weight;
  }

  const emptyIndex = shards.findIndex((shard) => shard.length === 0);
  if (emptyIndex >= 0) throw new Error(`shard ${emptyIndex} is empty`);
  const expected = discovered
    .flatMap((file) => shardUnits(manifest.find((entry) => entry.file === file)!))
    .map((entry) => entry.unit)
    .sort(compareFilenames);
  const assigned = shards.flat().sort(compareFilenames);
  if (assigned.length !== expected.length ||
      assigned.some((unit, index) => unit !== expected[index])) {
    throw new Error("shard assignment is not the discovered set exactly once");
  }
  return { shards, totals };
}

// Narrows a shard plan to a listed subset of the discovered files, such as the
// macOS platform list, while keeping each file's checked-in weight.
export function restrictToFiles(
  discoveredFiles: string[],
  manifestValue: unknown,
  listValue: unknown,
): { files: string[]; manifest: WeightEntry[] } {
  if (!Array.isArray(listValue) || listValue.length === 0) {
    throw new Error("file list must be a non-empty array");
  }
  const discovered = new Set(discoveredFiles);
  const listed = new Set<string>();
  for (const file of listValue) {
    if (typeof file !== "string" || !discovered.has(file)) {
      throw new Error(`listed file is not a discovered test: ${String(file)}`);
    }
    if (listed.has(file)) throw new Error(`duplicate listed file: ${file}`);
    listed.add(file);
  }
  const manifest = parseManifest(manifestValue).filter((entry) => listed.has(entry.file));
  return { files: [...listed], manifest };
}

export function selectShard(plan: ShardPlan, shardIndex: number): string[] {
  if (!Number.isSafeInteger(shardIndex) ||
      shardIndex < 0 || shardIndex >= plan.shards.length) {
    throw new Error(`invalid shard index: ${shardIndex}`);
  }
  return plan.shards[shardIndex]!;
}

type ParsedArgs = {
  shardCount: number;
  shardIndex: number;
  weightsPath?: string;
  listPath?: string;
};

function parseIntegerFlag(flag: string, raw: string): number {
  const value = /^\d+$/.test(raw) ? Number(raw) : NaN;
  if (!Number.isSafeInteger(value)) throw new Error(`invalid ${flag}: ${raw}`);
  return value;
}

function parseArgs(args: string[]): ParsedArgs {
  let shardCountRaw: string | undefined;
  let shardIndexRaw: string | undefined;
  let weightsPath: string | undefined;
  let listPath: string | undefined;

  for (let index = 0; index < args.length; index += 1) {
    const flag = args[index]!;
    if (
      flag !== "--shard-count" &&
      flag !== "--shard-index" &&
      flag !== "--weights" &&
      flag !== "--only"
    ) {
      throw new Error(`unknown argument: ${flag}`);
    }
    if (index + 1 >= args.length) {
      throw new Error(`missing ${flag} value`);
    }
    const value = args[index + 1]!;
    index += 1;
    if (flag === "--shard-count") {
      if (shardCountRaw !== undefined) throw new Error(`duplicate argument: ${flag}`);
      shardCountRaw = value;
    } else if (flag === "--shard-index") {
      if (shardIndexRaw !== undefined) throw new Error(`duplicate argument: ${flag}`);
      shardIndexRaw = value;
    } else if (flag === "--weights") {
      if (weightsPath !== undefined) throw new Error(`duplicate argument: ${flag}`);
      weightsPath = value;
    } else {
      if (listPath !== undefined) throw new Error(`duplicate argument: ${flag}`);
      listPath = value;
    }
  }

  if (shardCountRaw === undefined) throw new Error("missing --shard-count");
  if (shardIndexRaw === undefined) throw new Error("missing --shard-index");
  const shardCount = parseIntegerFlag("--shard-count", shardCountRaw);
  const shardIndex = parseIntegerFlag("--shard-index", shardIndexRaw);
  return { shardCount, shardIndex, weightsPath, listPath };
}

function run(args: string[]): void {
  const { shardCount, shardIndex, weightsPath, listPath } = parseArgs(args);
  let manifest: unknown = JSON.parse(
    readFileSync(
      weightsPath !== undefined
        ? resolve(import.meta.dir, weightsPath)
        : join(import.meta.dir, "ci-shard-weights.json"),
      "utf8",
    ),
  );
  let discovered = readdirSync(import.meta.dir, { withFileTypes: true })
    .filter((entry) => entry.isFile() && entry.name.endsWith(".test.ts"))
    .map((entry) => entry.name);
  if (listPath !== undefined) {
    const list = JSON.parse(readFileSync(resolve(import.meta.dir, listPath), "utf8"));
    checkManifestCovers(discovered, manifest);
    const restricted = restrictToFiles(discovered, manifest, list);
    discovered = restricted.files;
    manifest = restricted.manifest;
  }
  const plan = buildShardPlan(discovered, manifest, shardCount);
  const selected = selectShard(plan, shardIndex);

  for (let index = 0; index < plan.shards.length; index += 1) {
    console.error(
      `E2E shard ${index}/${shardCount}: weight=${plan.totals[index]} files=${plan.shards[index]!.join(",")}`,
    );
  }
  process.stdout.write(`${selected.join("\n")}\n`);
}

if (import.meta.main) {
  try {
    run(process.argv.slice(2));
  } catch (error) {
    console.error(error instanceof Error ? error.message : error);
    process.exitCode = 1;
  }
}
