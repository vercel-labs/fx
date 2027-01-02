// Default user-profile auto mode keeps `git status` direct while routing
// `git diff` and `git log` through automatic review.
//
//   auto mode, default user profile, clean repository
//   ├── git status --short      -> direct (0 reviews)   GITREVIEW-1
//   ├── git diff                -> reviewed (1 review)  GITREVIEW-1
//   └── git log --oneline -n 1  -> reviewed (1 review)  GITREVIEW-1
import { parseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

export default [
  {
    name: "GITREVIEW-1: auto mode reviews git diff and git log while keeping git status direct",
    setup: { mode: "auto", saveRequests: true },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'cd "$WS" && printf "one\\n" > note.txt && git add note.txt',
          'git -c user.name=t -c user.email=t@example.invalid commit -qm init',
          'printf "two\\n" > note.txt',
        ].join(" && "),
      );
      fx.model.runs("git status --short");
      fx.model.runs("git diff");
      fx.model.runs("git log --oneline -n 1");
      fx.model.says("GITREVIEW DONE");
      await fx.open();
      await fx.type("Inspect status, diff, and log.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITREVIEW DONE", 15);
      await fx.look();

      const req = JSON.parse(await fx.box.read("/box/run/req-4.json")) as {
        prompt?: Array<{ content?: Array<Record<string, any>> }>;
      };
      const results = (req.prompt ?? [])
        .flatMap((m) => m.content ?? [])
        .filter((p) => p.type === "tool-result")
        .map((p) => (typeof p.output?.value === "string" ? p.output.value : JSON.stringify(p)));
      const snaps = results.map((raw) => parseShellResult(raw) as { state?: string; exit_code?: number; output_delta?: string });
      const allOk = snaps.length === 3 && snaps.every((s) => s.state === "completed" && s.exit_code === 0);
      check.result(`all 3 git commands completed with exit 0 (got ${snaps.length})`, allOk);
      check.result("git status reported modified note.txt", (snaps[0]?.output_delta ?? "").includes("M note.txt"));
      check.result("git diff reported +two", (snaps[1]?.output_delta ?? "").includes("+two"));
      check.result("git log reported init commit", (snaps[2]?.output_delta ?? "").includes("init"));
      check.way(`2 reviews (got ${fx.count("model.review")})`, fx.count("model.review") === 2);
      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 3
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 4
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "GITREVIEW DONE"]);
    },
  },
] satisfies Story[];
