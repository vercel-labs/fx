// The pure-core-imports check of verify.ts: what the transcript window core's
// production code, everything above its `// Tests` line, may not hold.
// purity.test.ts tests it.
import { readFileSync } from "node:fs";

/// Everything the core may not do, by the text that would do it.
const IMPURE = [/@import\("(?!std")/, /std\.time/, /std\.Io/, /std\.fs/, /std\.process/, /std\.posix/, /std\.os/, /std\.Thread/, /@cImport/, /std\.crypto\.random/, /^var /m];

/// What the production code of the Zig file at `path` holds that the core may
/// not hold, one entry for each finding.
export function impurities(path: string): string[] {
  const source = readFileSync(path, "utf8");
  const code = source.slice(0, source.indexOf("// Tests"));
  return IMPURE.filter((pattern) => pattern.test(code)).map(String);
}
