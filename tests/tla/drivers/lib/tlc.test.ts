import { expect, test } from "bun:test";
import { distinctStatesOf, summaryCountsOf } from "./tlc";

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

// A run past a million states, with a progress line before its summary.
const LARGE = [
  "Progress(31) at 2026-11-29 01:00:00: 1,230 states generated (1,230 s/min), 1,230 distinct states found (1,230 ds/min), 7 states left on queue.",
  "Model checking completed. No error has been found.",
  "9,207,113 states generated, 3,533,630 distinct states found, 0 states left on queue.",
  "The depth of the complete state graph search is 41.",
].join("\n");

test("the summary's counts are the final summary's, with their commas read", () => {
  expect(summaryCountsOf(LARGE)).toEqual({ generated: 9207113, distinct: 3533630, left: 0 });
  expect(distinctStatesOf(LARGE)).toBe(3533630);
});

test("a run stopped with states on the queue gives them", () => {
  expect(summaryCountsOf("12 states generated, 9 distinct states found, 3 states left on queue.")).toEqual({ generated: 12, distinct: 9, left: 3 });
});

test("a run with only a progress line gives no summary", () => {
  expect(summaryCountsOf(LARGE.split("\n")[0]!)).toBeNull();
});

// A run that prints its summary twice, the second after more work.
const TWO_SUMMARIES = [
  "100 states generated, 90 distinct states found, 0 states left on queue.",
  "Model checking completed. No error has been found.",
  "1,234 states generated, 1,000 distinct states found, 0 states left on queue.",
].join("\n");

test("with two summaries that differ, the last one is read", () => {
  expect(summaryCountsOf(TWO_SUMMARIES)).toEqual({ generated: 1234, distinct: 1000, left: 0 });
});

test("a comma with no digits is no summary count", () => {
  expect(summaryCountsOf(", states generated, , distinct states found, , states left on queue.")).toBeNull();
});

test("a bare-comma line before a summary is skipped", () => {
  const output = [", states generated, , distinct states found, , states left on queue.", "7 states generated, 5 distinct states found, 0 states left on queue."].join("\n");
  expect(summaryCountsOf(output)).toEqual({ generated: 7, distinct: 5, left: 0 });
});

test("an empty string gives no summary", () => {
  expect(summaryCountsOf("")).toBeNull();
});
