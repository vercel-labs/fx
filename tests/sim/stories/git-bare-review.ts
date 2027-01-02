// Auto mode reviews and runs plain git commands inside a bare repository
// instead of refusing them with the unsafe-git hold message.
//
//   auto mode in bare repo, reviewer clears
//   └── git log --oneline -> 1 review, exits 0 with commit history   GITBARE-1
import { tryParseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

const HOLD_TEXT = "fx did not run this git command";

export default [
  {
    name: "GITBARE-1: auto mode reviews and runs git log in a bare repository",
    setup: { mode: "auto", saveRequests: true },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'rm -rf "$WS/.git" "$WS"/*',
          'cd "$WS" && git init --bare -q .',
          'cd "$WS" && awk \'BEGIN { for (i = 0; i < 3; i++) { printf "commit refs/heads/main\\nmark :%d\\ncommitter Sam <sam@example.invalid> %d +0000\\ndata <<EOF\\nbare-commit-%03d\\nEOF\\n", i + 1, 1700000000 + i * 60, i; if (i > 0) printf "from :%d\\n", i; printf "M 100644 inline f.txt\\ndata <<EOF\\nv%d\\nEOF\\n\\n", i } }\' | git fast-import --force --quiet',
          'cd "$WS" && git symbolic-ref HEAD refs/heads/main',
        ].join(" && "),
      );
      fx.model.runs("git log --oneline");
      fx.model.says("GITBARE DONE");
      await fx.open();
      await fx.type("Show git log.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITBARE DONE", 15);
      await fx.look();

      const req = JSON.parse(await fx.box.read("/box/run/req-2.json")) as {
        prompt?: Array<{ content?: Array<Record<string, any>> }>;
      };
      const part = (req.prompt ?? []).flatMap((m) => m.content ?? []).find((p) => p.type === "tool-result");
      const raw = typeof part?.output?.value === "string" ? part.output.value : JSON.stringify(part ?? {});
      const snap = tryParseShellResult(raw) as { state?: string; exit_code?: number; output_delta?: string } | null;
      const out = snap?.output_delta ?? "";
      check.result(`git log was not held (got ${raw.slice(0, 120)})`, !raw.includes(HOLD_TEXT));
      check.result(
        `git log completed with exit 0 (got ${String(snap?.state)}/${String(snap?.exit_code)})`,
        snap?.state === "completed" && snap?.exit_code === 0,
      );
      check.result(
        `bare commit history returned (got ${out.trim().slice(0, 120)})`,
        out.includes("bare-commit-002") && out.includes("bare-commit-000"),
      );
      check.way(`1 review (got ${fx.count("model.review")})`, fx.count("model.review") === 1);
      check.screens(await fx.screens(), ["Working", "GITBARE DONE"]);
    },
  },
] satisfies Story[];
