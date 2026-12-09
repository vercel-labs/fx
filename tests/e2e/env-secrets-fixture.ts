import { expect } from "bun:test";
import { readFileSync } from "node:fs";

// Sentinel secrets for `env_secrets` (src/core/config/env_secrets.zig): each
// row says what a program that fx starts gets with the rule on. With the rule
// off, every program gets every value as it is. None is a real secret; each
// value is unique, so a test can look for it anywhere.
export const ENV_SECRET_ROWS = [
  { name: "K13_SENTINEL_TOKEN", value: "k13-sentinel-token-value-7d1f", on: "removed" },
  { name: "OPENAI_API_KEY", value: "sk-k13sentinelopenaikey00017d1f", on: "removed" },
  { name: "K13_DB_URL", value: "postgres://k13user:k13sentinelpass7d1f@db.example.test/app", on: "removed" },
  { name: "K13_PLAIN_AWS", value: "AKIAK13SENTINEL00001", on: "removed" },
  { name: "GH_TOKEN", value: "ghp_k13sentinelghtoken7d1f0000000000000000", on: "kept" },
  { name: "GITHUB_ENTERPRISE_TOKEN", value: "k13-sentinel-ghe-7d1f", on: "kept" },
  { name: "no_proxy", value: "127.0.0.1,localhost,k13.example.test", on: "kept" },
  { name: "STRIPE_SECRET_KEY", value: "rk_k13_sentinel_kept_by_you_7d1f", on: "kept" },
  { name: "K13_PLAIN", value: "plain-k13-value-7d1f", on: "kept" },
] as const;

/** The name the tests keep with `env_secrets.keep` or `FX_ENV_SECRETS_KEEP`. */
export const KEPT_BY_YOU = "STRIPE_SECRET_KEY";

/** The values a program must not get with the rule on. */
export const REMOVED_VALUES = ENV_SECRET_ROWS.filter((row) => row.on === "removed").map((row) => row.value);

/** The sentinel variables, to add to fx's environment. */
export function envSecretSentinels(): Record<string, string> {
  return Object.fromEntries(ENV_SECRET_ROWS.map((row) => [row.name, row.value]));
}

/**
 * A POSIX shell command that writes `NAME=value` or `NAME unset` for each
 * sentinel and for AI_GATEWAY_API_KEY to the file named by `$K13_OUT`. It
 * prints only these names, so no other variable of the test's environment
 * reaches the file.
 */
export function envReportCommand(outVariable = "K13_OUT"): string {
  const names = [...ENV_SECRET_ROWS.map((row) => row.name), "AI_GATEWAY_API_KEY"].join(" ");
  return `for n in ${names}; do if v=$(printenv "$n"); then printf '%s=%s\\n' "$n" "$v"; else printf '%s unset\\n' "$n"; fi; done > "$${outVariable}"`;
}

/** The report `envReportCommand` wrote: each name's value, or null when unset. */
export function readEnvReport(path: string): Record<string, string | null> {
  const report: Record<string, string | null> = {};
  for (const line of readFileSync(path, "utf8").split("\n")) {
    if (line.length === 0) continue;
    const unset = line.match(/^([A-Za-z_][A-Za-z0-9_]*) unset$/);
    if (unset) {
      report[unset[1]!] = null;
      continue;
    }
    const at = line.indexOf("=");
    report[line.slice(0, at)] = line.slice(at + 1);
  }
  return report;
}

/** With the rule off: every sentinel and the gateway key arrive as they are. */
export function expectEnvPassedOn(report: Record<string, string | null>, gatewayKey: string, label: string) {
  for (const row of ENV_SECRET_ROWS) {
    expect({ label, name: row.name, value: report[row.name] }).toEqual({ label, name: row.name, value: row.value });
  }
  expect({ label, value: report.AI_GATEWAY_API_KEY }).toEqual({ label, value: gatewayKey });
}

/** With the rule on: each removed row and the gateway key are gone; the rest arrive as they are. */
export function expectEnvSecretsRemoved(report: Record<string, string | null>, label: string) {
  for (const row of ENV_SECRET_ROWS) {
    const want = row.on === "removed" ? null : row.value;
    expect({ label, name: row.name, value: report[row.name] }).toEqual({ label, name: row.name, value: want });
  }
  expect({ label, value: report.AI_GATEWAY_API_KEY }).toEqual({ label, value: null });
}
