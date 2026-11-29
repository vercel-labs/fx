// The --only plan filter of the ACP drivers. --only takes one pattern. A bare,
// empty, or flag-like value, a pattern that is not valid, and a pattern that
// selects no plan are all refused with a plain message, before the driver
// writes a report or starts fx.

import { onlyValue } from "../lib/only-flag";

/// The plans that --only selects, or all of them when the command has no
/// --only. The pattern is compiled once, here.
export function selectPlans<T extends { name: string }>(plans: readonly T[]): T[] {
  const pattern = onlyValue(process.argv, "a plan pattern");
  if (pattern === undefined) return [...plans];
  let filter: RegExp;
  try {
    filter = new RegExp(pattern);
  } catch (error) {
    throw new Error(`--only ${pattern} is not a valid regular expression: ${(error as Error).message}`);
  }
  const selected = plans.filter((plan) => filter.test(plan.name));
  if (selected.length === 0) throw new Error(`--only ${pattern} matches no plan`);
  return selected;
}
