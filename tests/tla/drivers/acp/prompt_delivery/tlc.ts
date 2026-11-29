// TLC helpers for the ACP prompt-delivery checks: the shared runner in
// ../../lib/tlc.ts, pointed at the specs in tests/tla/acp/.
import { join } from "node:path";
import { TLA_ROOT, runTlc as runShared } from "../../lib/tlc";

export { outDir, sha256File, sha256Text, tlcToolchain, writeJson } from "../../lib/tlc";

export const SPEC_DIR = join(TLA_ROOT, "acp");

export function runTlc(dir: string, module: string, cfg: string, specs: string[], workers: number | "auto" = 1) {
  return runShared(dir, module, cfg, specs, SPEC_DIR, [], workers);
}
