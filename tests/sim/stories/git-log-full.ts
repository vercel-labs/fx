// Direct read-only git log without an explicit count in auto mode (clean profile)
// returns all commits without review (not silently capped at 100) while keeping
// repo git programs disabled.
import { parseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

export default [
  {
    name: "GITLOG-1: auto mode clean profile returns all 150 commits for plain git log without review",
    setup: { mode: "auto", saveRequests: true },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'printf "#!/bin/sh\\necho fired > \'$WS/gpg-fired.marker\'\\n" > "$WS/gpg.sh"',
          'chmod +x "$WS/gpg.sh"',
          'cd "$WS" && awk \'BEGIN { for (i = 0; i < 150; i++) { printf "commit refs/heads/main\\nmark :%d\\ncommitter Sam <sam@example.invalid> %d +0000\\ndata <<EOF\\ncommit-%03d\\nEOF\\n", i + 1, 1700000000 + i * 60, i; if (i > 0) printf "from :%d\\n", i; printf "M 100644 inline f.txt\\ndata <<EOF\\nv%d\\nEOF\\n\\n", i } }\' | git fast-import --force --quiet',
          'cd "$WS" && git checkout -q -B main main',
          'cd "$WS" && git config gpg.program "$WS/gpg.sh"',
          'cd "$WS" && git config format.pretty "format:%G? %s"',
        ].join(" && "),
      );
      fx.model.calls("shell", { request: { action: "run", command: "git log --oneline", profile: "clean" } });
      fx.model.says("GITLOG DONE");
      await fx.open();
      await fx.type("Show git log.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITLOG DONE", 15);
      await fx.look();

      const req = JSON.parse(await fx.box.read("/box/run/req-2.json")) as { prompt?: Array<{ content?: Array<Record<string, any>> }> };
      const part = (req.prompt ?? []).flatMap((m) => m.content ?? []).find((p) => p.type === "tool-result");
      const raw = typeof part?.output?.value === "string" ? part.output.value : JSON.stringify(part ?? {});
      const snap = parseShellResult(raw) as { state?: string; exit_code?: number; output_delta?: string };
      const lines = (snap.output_delta ?? "").split("\n").filter((ln) => ln.includes("commit-"));
      const fired = (await fx.box.run("test -e /data/ws/gpg-fired.marker")).code === 0;
      check.result(`git log completed with exit 0 (got ${snap.state}/${String(snap.exit_code)})`, snap.state === "completed" && snap.exit_code === 0);
      check.result(`all 150 commits returned (got ${lines.length})`, lines.length === 150 && lines[0]?.includes("commit-149") === true && lines[149]?.includes("commit-000") === true);
      check.result("repo gpg.program did not fire", !fired);
      check.way(`0 reviews (got ${fx.count("model.review")})`, fx.count("model.review") === 0);
      check.screens(await fx.screens(), ["Working", "GITLOG DONE"]);
    },
  },
] satisfies Story[];
