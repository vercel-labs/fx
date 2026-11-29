import { expect, test } from "bun:test";
import { distinctStatesOf } from "./tlc";

// TLC prints a progress line during a run and a final summary. Both name the
// distinct states, and a count of a thousand or more has commas.
const OUTPUT = [
  "Progress(20) at 2026-11-28 23:40:00: 1,230 states generated (1,230 s/min), 1,230 distinct states found (1,230 ds/min), 0 states left on queue.",
  "Model checking completed. No error has been found.",
  "54,440 states generated, 54,440 distinct states found, 0 states left on queue.",
  "The depth of the complete state graph search is 33.",
].join("\n");

test("the distinct state count is the final summary's, with its commas read", () => {
  expect(distinctStatesOf(OUTPUT)).toBe(54440);
});

test("a run that prints no distinct state count gives null", () => {
  expect(distinctStatesOf("Model checking completed. No error has been found.")).toBeNull();
});

test("a run with no distinct states gives 0", () => {
  expect(distinctStatesOf("0 states generated, 0 distinct states found, 0 states left on queue.")).toBe(0);
});

test("a comma with no digits is no count", () => {
  expect(distinctStatesOf(", distinct states found")).toBeNull();
});
