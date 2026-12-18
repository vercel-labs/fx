import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "../../../tests/e2e/tmux-helpers";
import {
  assert,
  assertEqual,
  assertIncludes,
  runFxWorkload,
  runWorkload,
  workloadEnv,
} from "./lib/harness";

function lastToolResult(body: string): string {
  const prompt = JSON.parse(body).prompt as Array<{ role?: string; content?: unknown }>;
  const toolMessages = prompt.filter((message) => message.role === "tool");
  const latest = toolMessages[toolMessages.length - 1];
  return JSON.stringify(latest ?? {});
}

function toolResultCount(body: string): number {
  const prompt = JSON.parse(body).prompt as Array<{ role?: string; content?: unknown }>;
  let count = 0;
  for (const message of prompt) {
    if (message.role !== "tool" || !Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result") count += 1;
    }
  }
  return count;
}

await runWorkload("file-search-edits", async (ctx) => {
  const root = ctx.createRoot("file-tools");
  writeFileSync(join(root.workspace, ".gitignore"), "ignored_dir/\n*.bak\n");
  mkdirSync(join(root.workspace, "ignored_dir"), { recursive: true });
  writeFileSync(join(root.workspace, "ignored_dir", "secret.ts"), "export const NEEDLE_TOKEN = 999;\n");

  const fillerLines = Array.from(
    { length: 36 },
    (_, line) =>
      `// line ${line}: MixedCaseSearchTarget alphaBetaGamma url=https://example.com/pkg/line-${line} status=ready`,
  ).join("\n");

  for (let i = 0; i < 240; i++) {
    const dir = join(root.workspace, "packages", `mod_${String(i % 12).padStart(2, "0")}`);
    mkdirSync(dir, { recursive: true });
    const marker = i === 17 ? "NEEDLE_TOKEN = 41" : `VALUE_${i} = ${i}`;
    const extraHit = i % 15 === 0 ? `export const TelemetrySignal_${i} = "MixedCaseProbe";` : "";
    writeFileSync(
      join(dir, `file_${String(i).padStart(3, "0")}.ts`),
      [
        `// synthetic module ${i}`,
        `export const ${marker};`,
        `export function compute_${i}(x: number): number {`,
        `  return x + ${i};`,
        `}`,
        extraHit,
        fillerLines,
        "",
      ].join("\n"),
    );
  }

  const targetRel = "packages/mod_05/file_017.ts";
  const targetAbs = join(root.workspace, targetRel);
  const createdRel = "packages/mod_05/summary.ts";
  const createdAbs = join(root.workspace, createdRel);

  let globResult = "";
  let grepResult = "";
  let grepCiResult = "";

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway((body) => {
      const n = toolResultCount(body);
      if (n === 0) {
        return fakeGatewayToolCall("c_glob", "glob_files", { pattern: "**/*.ts" });
      }
      if (n === 1) {
        globResult = lastToolResult(body);
        return fakeGatewayToolCall("c_grep_ci", "grep_files", {
          pattern: "mixedcaseprobe",
          case_insensitive: true,
        });
      }
      if (n === 2) {
        grepCiResult = lastToolResult(body);
        return fakeGatewayToolCall("c_grep", "grep_files", { pattern: "NEEDLE_TOKEN" });
      }
      if (n === 3) {
        grepResult = lastToolResult(body);
        return fakeGatewayToolCall("c_read", "read_file", {
          path: targetRel,
          start_line: 1,
          line_count: 5,
          for_edit: true,
        });
      }
      if (n === 4) {
        const readOut = lastToolResult(body);
        const match = /<edit_range>(v1:\d+:\d+:[0-9a-f]{64})<\/edit_range>/.exec(readOut);
        assert(match?.[1], `expected <edit_range> token in read_file output: ${readOut}`);
        return fakeGatewayToolCall("c_edit_range", "edit_file", {
          path: targetRel,
          edit_range: match[1],
          old_string: "export const NEEDLE_TOKEN = 41;",
          new_string: "export const NEEDLE_TOKEN = 42;",
        });
      }
      if (n === 5) {
        return fakeGatewayToolCall("c_edit_plain", "edit_file", {
          path: targetRel,
          old_string: "return x + 17;",
          new_string: "return x + 18;",
        });
      }
      if (n === 6) {
        return fakeGatewayToolCall("c_write", "write_file", {
          path: createdRel,
          content: "export const UPDATED_TARGET = \"packages/mod_05/file_017.ts\";\n",
        });
      }
      return fakeGatewayFinalText("FILE_SEARCH_EDITS_OK");
    }),
  );

  const env = workloadEnv(root.home, gateway);
  const run = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "--no-save", "Locate NEEDLE_TOKEN, update file_017.ts, and write summary.ts."],
    { cwd: root.workspace, env, timeoutMs: 45_000 },
  );
  assertEqual(run.code, 0, `file-search-edits exit (stderr: ${run.stderr})`);

  const parsed = JSON.parse(run.stdout.trim()) as {
    output: string;
    tool_calls: Array<{ name: string; status: string }>;
  };
  assertIncludes(parsed.output, "FILE_SEARCH_EDITS_OK", "final output");
  assertEqual(
    parsed.tool_calls.map((c) => `${c.name}:${c.status}`).join(","),
    "glob_files:success,grep_files:success,grep_files:success,read_file:success,edit_file:success,edit_file:success,write_file:success",
    "tool call sequence",
  );
  assertIncludes(globResult, "packages/mod_00/file_000.ts", "glob_files result");
  assert(!globResult.includes("ignored_dir/secret.ts"), "glob_files must respect .gitignore");
  assertIncludes(grepCiResult, "MixedCaseProbe", "case-insensitive grep_files result");
  assertIncludes(grepResult, "NEEDLE_TOKEN = 41", "grep_files result");
  assert(!grepResult.includes("ignored_dir/secret.ts"), "grep_files must respect .gitignore");

  const updated = readFileSync(targetAbs, "utf8");
  assertIncludes(updated, "export const NEEDLE_TOKEN = 42;", "verified edit_range edit");
  assertIncludes(updated, "return x + 18;", "plain edit_file edit");
  assert(existsSync(createdAbs), "write_file must create summary.ts");
  assertEqual(
    readFileSync(createdAbs, "utf8"),
    "export const UPDATED_TARGET = \"packages/mod_05/file_017.ts\";\n",
    "summary.ts content",
  );
});
