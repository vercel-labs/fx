// Runs a driver with arguments it must refuse, for the driver tests under
// tests/tla/drivers/ that check a driver refuses its arguments.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export type Refusal = { exit: number | null; output: string };

/// An executable stand-in for fx in `dir` that appends a line to `started`, in
/// `root`, each time it runs. A refusal test passes `bin` as FX_BIN and asserts
/// `started` does not exist.
export function loggingStub(root: string, dir = root): { bin: string; started: string } {
  const started = join(root, "started.log");
  const bin = join(dir, "fx");
  writeFileSync(bin, `#!/bin/sh\necho started >> ${shellQuote(started)}\n`, { mode: 0o755 });
  return { bin, started };
}

/// The one shellQuote for the drivers: POSIX single quotes, so a path with `$`, a
/// backquote, or `'` reaches sh as one word. It lives in this file, not in
/// context.ts, because context.ts makes a temp folder when it loads and this
/// file must load without it. context.ts re-exports it.
export function shellQuote(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`;
}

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
  // An ambient FX_TLA_CASE would name the driver's report folder fx-tla-<case>-*, and a test that counts report folders would then count it.
  const proc = Bun.spawn(["sh", "-c", `log="$1"; shift; exec bun "$0" "$@" > "$log" 2>&1`, driver, log, ...args], {
    env: { ...process.env, FX_SOUND: "0", FX_TLA_CASE: "driver", ...env },
  });
  const exit = await Promise.race([proc.exited, Bun.sleep(bound).then(() => null)]);
  if (exit === null) proc.kill();
  await proc.exited;
  return { exit, output: readFileSync(log, "utf8") };
}
