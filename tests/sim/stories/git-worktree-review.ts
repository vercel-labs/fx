// Auto mode reviews plain git diff when core.worktree points outside the
// repository root, even when no global filter is configured.
//
//   auto mode with core.worktree outside repo root, reviewer clears
//   └── git diff -> 1 review, exits 0 without unsafe-git hold   GITWORKTREE-1
import { tryParseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

const HOLD_TEXT = "fx did not run this git command";

export default [
  {
    name: "GITWORKTREE-1: auto mode reviews git diff when core.worktree leaves repository root",
    setup: { mode: "auto", saveRequests: true },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'OUT="$(dirname "$WS")/outside-wt"',
          'rm -rf "$OUT" "$WS/.git" "$WS"/*',
          'mkdir -p "$OUT"',
          'cd "$WS" && git init -q -b main',
          'printf "one\\n" > "$WS/f.txt"',
          'cd "$WS" && git add f.txt',
          'cd "$WS" && git -c user.name=Sam -c user.email=sam@example.invalid commit -qm init',
          'printf "outside-change\\n" > "$OUT/f.txt"',
          'cd "$WS" && git config core.worktree "$OUT"',
        ].join(" && "),
      );
      fx.model.runs("git diff");
      fx.model.says("GITWORKTREE DONE");
      await fx.open();
      await fx.type("Show git diff.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITWORKTREE DONE", 15);
      await fx.look();

      const req = JSON.parse(await fx.box.read("/box/run/req-2.json")) as {
        prompt?: Array<{ content?: Array<Record<string, any>> }>;
      };
      const part = (req.prompt ?? []).flatMap((m) => m.content ?? []).find((p) => p.type === "tool-result");
      const raw = typeof part?.output?.value === "string" ? part.output.value : JSON.stringify(part ?? {});
      const snap = tryParseShellResult(raw) as { state?: string; exit_code?: number; output_delta?: string } | null;
      const out = snap?.output_delta ?? "";
      check.result(`git diff was not held (got ${raw.slice(0, 120)})`, !raw.includes(HOLD_TEXT));
      check.result(
        `git diff completed with exit 0 (got ${String(snap?.state)}/${String(snap?.exit_code)})`,
        snap?.state === "completed" && snap?.exit_code === 0,
      );
      check.result(
        `git diff showed redirected worktree change (got ${out.trim().slice(0, 120)})`,
        out.includes("outside-change"),
      );
      check.way(`1 review (got ${fx.count("model.review")})`, fx.count("model.review") === 1);
      check.screens(await fx.screens(), ["Working", "GITWORKTREE DONE"]);
    },
  },
] satisfies Story[];
