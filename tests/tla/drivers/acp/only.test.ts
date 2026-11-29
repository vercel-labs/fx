// Checks the --only plan filter: which plans it selects for each pattern, and
// which --only arguments it refuses before a driver writes a report.
//
//   bun test ./tests/tla/drivers/acp/only.test.ts

import { expect, test } from "bun:test";
import { selectPlans } from "./only";

const plans = [
  { name: "d1-unset-is-auto" },
  { name: "d2-two-sessions" },
  { name: "d3-close-then-status" },
  { name: "t1-steer-joins-after-tool" },
  { name: "x-lanes-exclusive" },
];

/// The plans that `selectPlans` picks for the arguments after the script name, read from process.argv as a driver reads them.
function select(args: string[]): { name: string }[] {
  const saved = process.argv;
  process.argv = ["bun", "driver.ts", ...args];
  try {
    return selectPlans(plans);
  } finally {
    process.argv = saved;
  }
}

function names(args: string[]): string[] {
  return select(args).map((plan) => plan.name);
}

const NEEDS_PATTERN = "--only needs a plan pattern";

test("no --only selects every plan, as a copy", () => {
  expect(names([])).toEqual(plans.map((plan) => plan.name));
  expect(select([])).not.toBe(plans);
});

test("--only selects the plans its pattern matches", () => {
  expect(names(["--only", "^d1-"])).toEqual(["d1-unset-is-auto"]);
  expect(names(["--only", "d1|d3"])).toEqual(["d1-unset-is-auto", "d3-close-then-status"]);
  expect(names(["--only", "."])).toEqual(plans.map((plan) => plan.name));
});

test("--only takes a pattern that starts with one dash", () => {
  expect(names(["--only", "-close"])).toEqual(["d3-close-then-status"]);
});

test("--only with a pattern that contains an equals sign matches the plans, not the flag", () => {
  expect(() => names(["--only", "d1=x"])).toThrow("--only d1=x matches no plan");
});

test("--only with a pattern that matches no plan is refused", () => {
  expect(() => names(["--only", "^no-such$"])).toThrow("--only ^no-such$ matches no plan");
});

test("--only with no pattern, an empty pattern, or a flag after it is refused", () => {
  expect(() => names(["--only"])).toThrow(NEEDS_PATTERN);
  expect(() => names(["--only", ""])).toThrow(NEEDS_PATTERN);
  expect(() => names(["--only", "--model", "rules"])).toThrow(NEEDS_PATTERN);
  expect(() => names(["--only", "--only"])).toThrow(NEEDS_PATTERN);
  expect(() => names(["--only", "--only=d1"])).toThrow(NEEDS_PATTERN);
});

test("--only with a pattern that is not a valid regular expression is refused", () => {
  expect(() => names(["--only", "("])).toThrow("--only ( is not a valid regular expression");
});

test("--only=<pattern> is refused, even with an empty pattern", () => {
  expect(() => names(["--only=d1"])).toThrow("is not supported");
  expect(() => names(["--only="])).toThrow("is not supported");
});

test("--only and --only=<pattern> together are refused, in either order", () => {
  expect(() => names(["--only", "d1", "--only=d3"])).toThrow("is not supported");
  expect(() => names(["--only=d1", "--only", "d3"])).toThrow("is not supported");
});

test("a second --only is refused, whatever its pattern", () => {
  expect(() => names(["--only", "d1", "--only", "d3"])).toThrow("--only may be given only once");
  expect(() => names(["--only", "d3", "--only", "no-such"])).toThrow("--only may be given only once");
});
