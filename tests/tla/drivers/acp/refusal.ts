// Helpers for the driver tests that check a driver refuses its arguments.
// Shared by the ACP driver test files in the folders beside this one.
import { existsSync, readdirSync, readFileSync } from "node:fs";

export type Refusal = { exit: number | null; output: string };

/// The --only values an ACP driver must refuse before it writes a report, with
/// the plain message each one gets.
export const ONLY_REFUSALS: ReadonlyArray<readonly [string, string[], string]> = [
  ["a bare --only", ["--only"], "--only needs a plan pattern"],
  ["--only with an empty pattern", ["--only", ""], "--only needs a plan pattern"],
  ["--only followed by a flag", ["--only", "--model", "rules"], "--only needs a plan pattern"],
  ["--only with a pattern that is not valid", ["--only", "("], "--only ( is not a valid regular expression"],
];

/// Runs `bun driver args` with its output in `log`, so no pipe can hold the
/// test. A driver that accepts its arguments runs its plans instead, which
/// takes minutes, so it is stopped at `bound` ms and `exit` is null.
export async function runRefusal(
  driver: string,
  args: string[],
  env: Record<string, string>,
  log: string,
  bound = 60_000,
): Promise<Refusal> {
  // An ambient FX_TLA_CASE would name the driver's report folder fx-tla-<case>-*, which acpReports could count.
  const proc = Bun.spawn(["sh", "-c", `log="$1"; shift; exec bun "$0" "$@" > "$log" 2>&1`, driver, log, ...args], {
    env: { ...process.env, FX_SOUND: "0", FX_TLA_CASE: "driver", ...env },
  });
  const exit = await Promise.race([proc.exited, Bun.sleep(bound).then(() => null)]);
  if (exit === null) proc.kill();
  await proc.exited;
  return { exit, output: readFileSync(log, "utf8") };
}

/// The report folders an ACP driver wrote under `out`. context.ts makes an
/// fx-tla-driver-* folder on import, so only fx-tla-acp-* counts.
export function acpReports(out: string): string[] {
  if (!existsSync(out)) return [];
  return readdirSync(out).filter((name) => name.startsWith("fx-tla-acp-"));
}
