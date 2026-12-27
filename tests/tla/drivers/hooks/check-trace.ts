// The checker for outside tests: read the trace at `path` and return every broken rule.
import { existsSync, readFileSync } from "node:fs";
import { brokenRules, parseSteps, type Step } from "./steps";
export { leakedText } from "./steps";

export type TraceCheckOptions = { nonBlocking?: string[]; killed?: boolean };

/// Returns every broken hook-step rule in the trace at `path`, or an empty list when all hold.
/// A trace with no hook_step lines has no broken rules; tests that need steps call readSteps.
export function checkTrace(path: string, options: TraceCheckOptions = {}): string[] {
  if (!existsSync(path)) throw new Error(`fx wrote no trace at ${path}`);
  return brokenRules(parseSteps(readFileSync(path, "utf8")), options);
}

export function checkSteps(steps: Step[], options: TraceCheckOptions = {}): string[] {
  return brokenRules(steps, options);
}
