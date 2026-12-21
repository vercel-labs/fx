import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import { join } from "node:path";
import { python, type BaseCase, type Files } from "../base-prompt-cases";

export const extras = /(^|\/)(test_[^/]+\.py|[^/]+_test\.(go|py)|[^/]+\.(test|spec)\.[cm]?[jt]s|tests?\/[^/]+\.(py|sh|[jt]s|go))$/;

export function text(dir: string, path: string) {
  return readFileSync(join(dir, path), "utf8");
}

export function jsonMatches(dir: string, path: string, expected: unknown): string[] {
  return isDeepStrictEqual(JSON.parse(text(dir, path)), expected) ? [] : [`wrong data in ${path}`];
}

type Check = ["python" | "bun" | "sh", string];

// Checks run in the fixture, not in the runner's environment with its provider credentials.
export function runCheck(dir: string, [runtime, code]: Check): string[] {
  if (runtime === "python") return python(dir, code);
  try {
    const args = runtime === "sh" ? ["-ec", code] : ["-e", `import assert from 'node:assert/strict';\n${code}`];
    execFileSync(runtime === "bun" ? process.execPath : runtime, args, {
      cwd: dir, env: { PATH: process.env.PATH ?? "" }, timeout: 5000, stdio: ["ignore", "pipe", "pipe"],
    });
    return [];
  } catch (error) {
    const stderr = String((error as { stderr?: string }).stderr ?? "").trim();
    const message = (stderr.split("\n").find(line => /Error:|error:/.test(line)) ?? stderr).slice(0, 200);
    return [`${runtime} check failed: ${message || code.slice(0, 120)}`];
  }
}

export function behavior(id: string, prompt: string, files: Files, edits: Files, check: Check, partial?: Files, alsoChecked: string[] = []): BaseCase {
  return {
    id, prompt, files, edits, free: [...Object.keys(edits), ...alsoChecked], ignore: extras,
    partial: partial ?? Object.fromEntries(Object.entries(edits).slice(0, 1)),
    assert: dir => runCheck(dir, check),
  };
}

export function replace(source: string, old: string, next: string) {
  if (!source.includes(old)) throw new Error(`missing fixture text: ${old}`);
  return source.replace(old, () => next);
}
