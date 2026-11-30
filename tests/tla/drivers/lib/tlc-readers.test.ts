import { afterAll, beforeAll, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTlc } from "../mcp_host/tlc";
import { runChecks } from "../usage/model/model";
import { resetTlcToolchainForTests, shellQuote } from "./tlc";

// Made in beforeAll, not at load, so a filtered run that selects no test leaves nothing behind.
let root = "";
let tlcOutput = "";
const envKeys = ["JAVA_HOME", "TLA2TOOLS_JAR"] as const;
const savedEnv: Record<string, string | undefined> = {};
const BARE_COMMA = ", states generated, , distinct states found, , states left on queue.";

function summary(generated: string, distinct: string, queued: string): string {
  return `${generated} states generated, ${distinct} distinct states found, ${queued} states left on queue.`;
}

beforeAll(() => {
  resetTlcToolchainForTests();
  for (const key of envKeys) savedEnv[key] = process.env[key];
  root = mkdtempSync(join(tmpdir(), "tlc-readers-"));
  tlcOutput = join(root, "tlc-output.txt");
  const binDir = join(root, "java-home", "bin");
  mkdirSync(binDir, { recursive: true });
  const java = join(binDir, "java");
  writeFileSync(
    java,
    `#!/bin/sh\nif [ "$1" = "-version" ]; then echo "openjdk version fake" >&2; exit 0; fi\ncat ${shellQuote(tlcOutput)}\n`,
  );
  chmodSync(java, 0o755);
  const jar = join(root, "tla2tools.jar");
  writeFileSync(jar, "not a jar\n");
  process.env.JAVA_HOME = join(root, "java-home");
  process.env.TLA2TOOLS_JAR = jar;
});

afterAll(() => {
  for (const key of envKeys) {
    if (savedEnv[key] === undefined) delete process.env[key];
    else process.env[key] = savedEnv[key];
  }
  resetTlcToolchainForTests();
  if (root !== "") rmSync(root, { recursive: true, force: true });
});

async function mcpHostCounts(label: string, output: string) {
  writeFileSync(tlcOutput, output);
  const run = await runTlc({ outDir: root, label, module: "McpHost", cfgText: "SPECIFICATION Spec\n" });
  return [run.generated, run.distinct, run.queued];
}

async function usageDistinct(label: string, output: string) {
  writeFileSync(tlcOutput, output);
  const [result] = await runChecks(join(root, label), /^ideal$/);
  return result?.distinct;
}

test("mcp_host reads the last of two summaries", async () => {
  const output = `${summary("100", "90", "0")}\n${summary("1,234", "1,000", "5")}\n`;
  expect(await mcpHostCounts("mcp-two", output)).toEqual([1234, 1000, 5]);
});

test("mcp_host strips the commas of a large count", async () => {
  expect(await mcpHostCounts("mcp-comma", `${summary("54,440", "54,440", "0")}\n`)).toEqual([54440, 54440, 0]);
});

test("mcp_host gives no count for a bare comma, not zero", async () => {
  expect(await mcpHostCounts("mcp-bare", `${BARE_COMMA}\n`)).toEqual([undefined, undefined, undefined]);
});

test("mcp_host keeps a real zero", async () => {
  expect(await mcpHostCounts("mcp-zero", `${summary("0", "0", "0")}\n`)).toEqual([0, 0, 0]);
});

test("usage gives no distinct count when the last summary has queued states", async () => {
  const output = `${summary("100", "90", "0")}\n${summary("1,234", "1,000", "5")}\n`;
  expect(await usageDistinct("usage-queued", output)).toBeUndefined();
});

test("usage reads the distinct count of the last summary with an empty queue", async () => {
  const output = `${summary("100", "90", "5")}\n${summary("1,234", "1,000", "0")}\n`;
  expect(await usageDistinct("usage-last", output)).toBe(1000);
});

test("usage strips the commas of a large distinct count", async () => {
  expect(await usageDistinct("usage-comma", `${summary("54,440", "54,440", "0")}\n`)).toBe(54440);
});

test("usage gives no distinct count for a bare comma", async () => {
  expect(await usageDistinct("usage-bare", "7 states generated, , distinct states found, 0 states left on queue.\n")).toBeUndefined();
});

test("usage keeps a real zero distinct count", async () => {
  expect(await usageDistinct("usage-zero", `${summary("0", "0", "0")}\n`)).toBe(0);
});
