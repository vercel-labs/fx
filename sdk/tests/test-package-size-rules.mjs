#!/usr/bin/env node
// Checks the rules in package-size-rules.mjs with made-up sizes: the growth
// limits on each event, the ci:size-growth label, an older base, no base,
// the ceilings, and a ceiling change mixed with other files. Each case prints
// PASS or FAIL, and the process exits 1 when any case fails.
//
//   node sdk/tests/test-package-size-rules.mjs [rules module]
//
// The optional argument loads another copy of the module, such as one with a
// rule broken on purpose, to show that the cases catch it.
import { strict as assert } from "node:assert";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const modulePath = process.argv[2] ? pathToFileURL(resolve(process.argv[2])).href : new URL("./package-size-rules.mjs", import.meta.url).href;
const { judgePackageSizes, CEILINGS_FILE, GROWTH_LABEL } = await import(modulePath);

const BASE_COMMIT = "1111111111111111111111111111111111111111";
const ANCESTOR_COMMIT = "2222222222222222222222222222222222222222";
const cases = [];

function test(name, body) {
  cases.push({ name, body });
}

// One package and metric, `libfx packed`, with a base of 100,000 bytes and a
// ceiling far away unless a case sets them.
function judge({ bytes, baseBytes = 100_000, ceiling = 200_000, base, event = "pull_request", growthLabel = false, changedFiles = null }) {
  return judgePackageSizes({
    measured: { libfx: { packed: bytes } },
    ceilings: { libfx: { packed: ceiling } },
    base: base === undefined ? { commit: BASE_COMMIT, exact: true, sizes: { libfx: { packed: baseBytes } } } : base,
    event,
    growthLabel,
    changedFiles,
  });
}

function assertClean(result) {
  assert.deepEqual(result.warnings, []);
  assert.deepEqual(result.failures, []);
}

test("a growth below 0.25% passes", () => {
  const result = judge({ bytes: 100_240 });
  assertClean(result);
  assert.deepEqual(result.lines, [`libfx packed: 100240 of 200000 bytes (50%), +0.24% against ${BASE_COMMIT.slice(0, 10)}`]);
});

test("a growth from 0.25% to 1% warns on every event", () => {
  for (const [event, bytes] of [["pull_request", 100_250], ["merge_group", 100_600], ["push", 101_000]]) {
    const result = judge({ bytes, event });
    assert.deepEqual(result.failures, [], event);
    assert.equal(result.warnings.length, 1, event);
    assert.equal(result.warnings[0], `libfx packed grew ${(bytes / 1000 - 100).toFixed(2)}% (100000 to ${bytes} bytes) against ${BASE_COMMIT}`, event);
  }
});

test("a growth above 1% fails on a pull request", () => {
  const result = judge({ bytes: 101_001 });
  assert.deepEqual(result.warnings, []);
  assert.equal(result.failures.length, 1);
  assert.match(result.failures[0], /libfx packed grew 1\.00% \(100000 to 101001 bytes\) against the base 1{40}, more than 1%/);
  assert.ok(result.failures[0].includes(GROWTH_LABEL), "the failure names the label that allows it");
});

test("the ci:size-growth label turns that failure into a warning", () => {
  const result = judge({ bytes: 105_000, growthLabel: true });
  assert.deepEqual(result.failures, []);
  assert.equal(result.warnings.length, 1);
  assert.match(result.warnings[0], /grew 5\.00% .*allowed by the ci:size-growth label/);
});

test("a growth above 1% only warns on merge_group and push", () => {
  for (const event of ["merge_group", "push"]) {
    const result = judge({ bytes: 105_000, event });
    assert.deepEqual(result.failures, [], event);
    assert.equal(result.warnings.length, 1, event);
    assert.ok(result.warnings[0].includes(`on ${event} this only warns`), event);
  }
});

test("a growth above 1% against an older ancestor only warns and names it", () => {
  const base = { commit: ANCESTOR_COMMIT, exact: false, sizes: { libfx: { packed: 100_000 } } };
  const result = judge({ bytes: 105_000, base });
  assert.deepEqual(result.failures, []);
  assert.equal(result.warnings.length, 1);
  assert.ok(result.warnings[0].includes(ANCESTOR_COMMIT), result.warnings[0]);
  assert.match(result.warnings[0], /an older commit than the base/);
  assert.ok(result.lines.some((line) => line.includes(ANCESTOR_COMMIT)), "a line says which commit the base sizes are from");
});

test("with no base only the ceilings are checked, and a warning says so", () => {
  const result = judge({ bytes: 150_000, base: null });
  assert.deepEqual(result.failures, []);
  assert.deepEqual(result.warnings, ["No base package sizes were found, so only the ceilings were checked, not the growth"]);
  assert.deepEqual(result.lines, ["libfx packed: 150000 of 200000 bytes (75%)"]);
  const over = judge({ bytes: 200_001, base: null, event: "push" });
  assert.equal(over.failures.length, 1);
});

test("over the ceiling fails on every event, even with the label", () => {
  for (const event of ["pull_request", "merge_group", "push", "workflow_dispatch"]) {
    const result = judge({ bytes: 100_001, baseBytes: 100_001, ceiling: 100_000, event, growthLabel: true });
    assert.equal(result.failures.length, 1, event);
    assert.match(result.failures[0], /^libfx packed: 100001 bytes is over its ceiling of 100000/, event);
  }
});

test("within 2% of the ceiling warns, and further away does not", () => {
  const near = judge({ bytes: 98_000, baseBytes: 98_000, ceiling: 100_000 });
  assert.deepEqual(near.failures, []);
  assert.equal(near.warnings.length, 1);
  assert.match(near.warnings[0], /^libfx packed: 98000 bytes is within 2% of its ceiling of 100000/);
  for (const event of ["merge_group", "push"]) assert.equal(judge({ bytes: 99_999, baseBytes: 99_999, ceiling: 100_000, event }).warnings.length, 1, event);
  assertClean(judge({ bytes: 97_999, baseBytes: 97_999, ceiling: 100_000 }));
});

test("a shrink always passes", () => {
  for (const event of ["pull_request", "merge_group", "push"]) {
    const result = judge({ bytes: 50_000, event });
    assertClean(result);
    assert.ok(result.lines[0].endsWith(`, -50.00% against ${BASE_COMMIT.slice(0, 10)}`), result.lines[0]);
  }
});

test("a ceiling change with other files fails on a pull request", () => {
  const mixed = [{ status: "M", path: CEILINGS_FILE }, { status: "M", path: "sdk/engine.js" }];
  const result = judge({ bytes: 100_000, changedFiles: mixed });
  assert.equal(result.failures.length, 1);
  assert.match(result.failures[0], /package-size-ceilings\.json changed together with other files \(sdk\/engine\.js\)\. Change a ceiling in a pull request of its own/);
  assertClean(judge({ bytes: 100_000, changedFiles: [{ status: "M", path: CEILINGS_FILE }] }));
  assertClean(judge({ bytes: 100_000, changedFiles: [{ status: "M", path: "sdk/engine.js" }] }));
  for (const event of ["merge_group", "push"]) assertClean(judge({ bytes: 100_000, event, changedFiles: mixed }));
});

test("the pull request that adds the ceilings file may change other files", () => {
  const added = [{ status: "A", path: CEILINGS_FILE }, { status: "M", path: "sdk/tests/test-package-size.mjs" }];
  assertClean(judge({ bytes: 100_000, changedFiles: added }));
});

test("a missing ceiling entry fails", () => {
  const result = judgePackageSizes({
    measured: { libfx: { packed: 10, unpacked: 20 }, "fx-sdk.js": { gzip: 5 } },
    ceilings: { libfx: { packed: 100 } },
    base: null,
    event: "push",
    growthLabel: false,
    changedFiles: null,
  });
  assert.deepEqual(result.failures, [
    "package-size-ceilings.json has no unpacked ceiling for libfx",
    "package-size-ceilings.json has no gzip ceiling for fx-sdk.js",
  ]);
});

let failed = 0;
for (const { name, body } of cases) {
  try {
    body();
    console.log(`PASS ${name}`);
  } catch (error) {
    failed++;
    console.log(`FAIL ${name}\n  ${String(error.message).split("\n").join("\n  ")}`);
  }
}
console.log(`${cases.length - failed} of ${cases.length} package size rule cases passed`);
if (failed > 0) process.exit(1);
