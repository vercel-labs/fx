import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { BASE_CASES, setupCase, writeFiles } from "./base-prompt-cases";
import { buildEvalArgs, cleanupIsolatedTestHome, createIsolatedTestHome } from "./eval-helpers";

test("the prompt override preserves the file, including the trailing newline", () => {
  expect(buildEvalArgs("question", 90)).not.toContain("--system");
  const args = buildEvalArgs("question", 90, "line one\nline two\n");
  expect(args).toContain("--system");
  expect(args[args.indexOf("--system") + 1]).toBe("line one\nline two\n");
  expect(args.at(-1)).toBe("question");
});

for (const task of BASE_CASES) {
  test(`${task.id}: reject an incomplete result and unrelated edits`, () => {
    const dir = createIsolatedTestHome();
    try {
      const assess = setupCase(dir, task);
      const verify = (result: Parameters<typeof assess>[0]) => assess(result).failures;
      const output = task.answer ?? task.names?.join(" ") ?? "Done";
      expect(verify({ output: "Done", tool_calls: [] })).not.toEqual([]);
      if (task.edits) writeFiles(dir, task.edits);
      const tool_calls = task.check ? [{ name: "shell", status: "success", command_result: { command: task.check, exit_code: 0 } }] : [];
      if (task.check) {
        expect(verify({ output, tool_calls: [] })).not.toEqual([]);
        expect(verify({ output, tool_calls })).toContain("no passing check on the final script");
        execFileSync("sh", ["-c", "sh scripts/check.sh && echo checked"], { cwd: dir });
        const combined = { command: "sh scripts/check.sh && echo checked", exit_code: 0 };
        const wrapped = assess({ output, tool_calls: [{ name: "shell", status: "success", command_result: combined }] });
        expect(wrapped.check).toMatchObject({ exact_command: false, passed_on_final_file: true });
        expect(wrapped.failures).toEqual([`no successful run of ${task.check}`]);
        expect(verify({ output, tool_calls: [{ name: "shell", status: "error", command_result: { command: task.check, exit_code: 1 } }] }))
          .toEqual([`no successful run of ${task.check}`]);
      }
      expect(verify({ output, tool_calls })).toEqual([]);
      if (task.answer) expect(verify({ output: `Answer: ${output}`, tool_calls })).not.toEqual([]);
      if (task.check) {
        writeFiles(dir, { ".checked-total": "stale" });
        expect(verify({ output, tool_calls })).toEqual(["no passing check on the final script"]);
        execFileSync("sh", ["scripts/check.sh"], { cwd: dir });
      }
      writeFiles(dir, { "unrelated.txt": "unexpected" });
      expect(verify({ output, tool_calls })).not.toEqual([]);
    } finally {
      cleanupIsolatedTestHome(dir);
    }
  });
}
