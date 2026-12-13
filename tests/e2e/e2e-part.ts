// Runs one part of an E2E file. tests/e2e/ci-run-files.sh sets
// FX_E2E_PART=<part>/<parts> for a file that a shard weight manifest splits
// with "parts", and the file imports afterEach, describe, expect, and test
// from here instead of bun:test. A hash of each test's name picks its part, so
// the split is the same on every run and each test runs in exactly one part.
// Without FX_E2E_PART every test runs.
import { appendFileSync } from "node:fs";
import { test as bunTest } from "bun:test";

export { afterEach, describe, expect } from "bun:test";

type Register = (name: string, ...rest: any[]) => void;

// FNV-1a over the name's UTF-8 bytes.
export function testPart(name: string, parts: number): number {
  let hash = 0x811c9dc5;
  for (const byte of new TextEncoder().encode(name)) {
    hash = Math.imul(hash ^ byte, 0x01000193) >>> 0;
  }
  return (hash % parts) + 1;
}

export function parsePart(raw: string | undefined): { part: number; parts: number } | undefined {
  if (raw === undefined || raw === "") return undefined;
  const match = /^([1-9][0-9]*)\/([1-9][0-9]*)$/.exec(raw);
  const part = match ? Number(match[1]) : NaN;
  const parts = match ? Number(match[2]) : NaN;
  // Past Number.MAX_SAFE_INTEGER, digits read as another number or as Infinity.
  if (!Number.isSafeInteger(part) || !Number.isSafeInteger(parts) || part > parts) {
    throw new Error(`FX_E2E_PART must be <part>/<parts>, such as 1/2: ${raw}`);
  }
  return { part, parts };
}

const selected = parsePart(process.env.FX_E2E_PART);

// With FX_E2E_PART_LIST set to a file, each test of the part is appended to it
// as a JSON string on its own line and skipped rather than run, so that
// tests/e2e/ci-shards.test.ts can check that the parts split the tests exactly.
const listPath = process.env.FX_E2E_PART_LIST || undefined;

// Neither name reaches fx, whose environment tests build from process.env.
delete process.env.FX_E2E_PART;
delete process.env.FX_E2E_PART_LIST;

function onlyInPart(register: Register): Register {
  return (name, ...rest) => {
    if (selected !== undefined && testPart(name, selected.parts) !== selected.part) return;
    if (listPath !== undefined) {
      appendFileSync(listPath, `${JSON.stringify(name)}\n`);
      bunTest.skip(name, () => {});
      return;
    }
    register(name, ...rest);
  };
}

export const test = Object.assign(onlyInPart(bunTest as Register), {
  skipIf: (condition: boolean) => onlyInPart(bunTest.skipIf(condition) as Register),
});
