// Helpers for the ACP driver tests that check a driver refuses its arguments.
// Shared by the ACP driver test files in the folders beside this one.
import { existsSync, readdirSync } from "node:fs";

export { runRefusal, type Refusal } from "../lib/refusal";

/// The --only values an ACP driver must refuse before it writes a report, with
/// the plain message each one gets.
export const ONLY_REFUSALS: ReadonlyArray<readonly [string, string[], string]> = [
  ["a bare --only", ["--only"], "--only needs a plan pattern"],
  ["--only with an empty pattern", ["--only", ""], "--only needs a plan pattern"],
  ["--only followed by a flag", ["--only", "--model", "rules"], "--only needs a plan pattern"],
  ["--only with a pattern that is not valid", ["--only", "("], "--only ( is not a valid regular expression"],
];

/// The report folders an ACP driver wrote under `out`. context.ts makes an
/// fx-tla-driver-* folder on import, so only fx-tla-acp-* counts.
export function acpReports(out: string): string[] {
  if (!existsSync(out)) return [];
  return readdirSync(out).filter((name) => name.startsWith("fx-tla-acp-"));
}
