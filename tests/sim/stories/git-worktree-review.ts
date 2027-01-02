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
  {
    name: "GITWT-1: verified linked worktree runs git status without review and reviews git diff",
    setup: { mode: "auto", saveRequests: true },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'MAIN="$(dirname "$WS")/main-repo"',
          'rm -rf "$MAIN" "$WS"',
          'mkdir -p "$MAIN"',
          'cd "$MAIN" && git init -q -b main',
          'printf "one\\n" > "$MAIN/f.txt"',
          'cd "$MAIN" && git add f.txt',
          'cd "$MAIN" && git -c user.name=Sam -c user.email=sam@example.invalid commit -qm init',
          'cd "$MAIN" && git worktree add -q -b wt-branch "$WS"',
          'printf "edited\\n" > "$WS/f.txt"',
        ].join(" && "),
      );
      fx.model.runs("git status --short");
      fx.model.runs("git diff");
      fx.model.says("GITWT DONE");
      await fx.open();
      await fx.type("Check status and diff.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITWT DONE", 15);
      await fx.look();

      const req3 = JSON.parse(await fx.box.read("/box/run/req-3.json")) as {
        prompt?: Array<{ content?: Array<Record<string, any>> }>;
      };
      const parts = (req3.prompt ?? []).flatMap((m) => m.content ?? []).filter((p) => p.type === "tool-result");
      const raw0 = typeof parts[0]?.output?.value === "string" ? parts[0].output.value : JSON.stringify(parts[0] ?? {});
      const raw1 = typeof parts[1]?.output?.value === "string" ? parts[1].output.value : JSON.stringify(parts[1] ?? {});
      const snap0 = tryParseShellResult(raw0) as { state?: string; exit_code?: number; output_delta?: string } | null;
      const snap1 = tryParseShellResult(raw1) as { state?: string; exit_code?: number; output_delta?: string } | null;
      check.result(
        `git status completed (got ${String(snap0?.state)}/${String(snap0?.exit_code)})`,
        snap0?.state === "completed" && snap0?.exit_code === 0 && (snap0?.output_delta ?? "").includes("f.txt"),
      );
      check.result(
        `git diff completed (got ${String(snap1?.state)}/${String(snap1?.exit_code)})`,
        snap1?.state === "completed" && snap1?.exit_code === 0 && (snap1?.output_delta ?? "").includes("edited"),
      );
      check.result(`neither command was held`, !raw0.includes(HOLD_TEXT) && !raw1.includes(HOLD_TEXT));
      check.way(`1 review total (got ${fx.count("model.review")})`, fx.count("model.review") === 1);
      check.screens(await fx.screens(), ["Working", "GITWT DONE"]);
    },
  },
] satisfies Story[];
